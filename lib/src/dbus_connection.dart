import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'dbus_message.dart';
import 'dbus_read_buffer.dart';
import 'dbus_socket_writer.dart';
import 'dbus_write_buffer.dart';

/// Shared framing and lifetime of an already connected D-Bus socket.
class DBusConnection {
  final RawSocket _socket;
  final void Function(String) _onAuthLine;
  final void Function(DBusMessage) _onMessage;
  final void Function(Object?, StackTrace?) _onClosed;
  final _readBuffer = DBusReadBuffer();
  late final DBusSocketWriter _writer;
  StreamSubscription<RawSocketEvent>? _subscription;
  final _closed = Completer<void>();
  var _terminated = false;
  var _messages = false;
  var _unixFdNegotiated = false;
  var _draining = false;
  Object? _error;
  StackTrace? _stackTrace;

  DBusConnection(this._socket,
      {required void Function(String) onAuthLine,
      required void Function(DBusMessage) onMessage,
      required void Function(Object?, StackTrace?) onClosed})
      : _onAuthLine = onAuthLine,
        _onMessage = onMessage,
        _onClosed = onClosed {
    _closed.future.ignore();
    _writer = DBusSocketWriter(_socket);
    _subscription = _socket.listen(_onEvent,
        onError: (Object error, StackTrace stack) => terminate(error, stack),
        onDone: terminate);
  }

  static bool get unixFdAvailable =>
      Platform.isLinux || Platform.isMacOS || Platform.isIOS;

  bool get supportsUnixFd =>
      unixFdAvailable && _socket.address.type == InternetAddressType.unix;

  void beginMessages({required bool unixFdNegotiated}) {
    if (_terminated) {
      return;
    }
    _messages = true;
    _unixFdNegotiated = unixFdNegotiated && supportsUnixFd;
    try {
      _drain();
    } catch (error, stack) {
      terminate(error, stack);
    }
  }

  Future<void> sendAuthLine(String line) async {
    await _send(utf8.encode('$line\r\n'));
  }

  Future<void> sendMessage(DBusMessage message) async {
    _checkOpen();
    if (!_messages) {
      throw StateError('D-Bus authentication is not complete');
    }
    var buffer = DBusWriteBuffer();
    buffer.writeMessage(message);
    if (buffer.resourceHandles.isNotEmpty && !_unixFdNegotiated) {
      throw UnsupportedError('Unix file descriptor passing is not available');
    }
    await _send(buffer.data, controlMessages: [
      if (buffer.resourceHandles.isNotEmpty)
        SocketControlMessage.fromHandles(buffer.resourceHandles)
    ]);
  }

  void _checkOpen() {
    if (_terminated) {
      Error.throwWithStackTrace(
          _error ?? StateError('D-Bus connection is closed'),
          _stackTrace ?? StackTrace.current);
    }
  }

  Future<void> _send(List<int> bytes,
      {List<SocketControlMessage> controlMessages = const []}) async {
    _checkOpen();
    try {
      await _writer.add(bytes, controlMessages: controlMessages);
    } catch (error, stack) {
      terminate(error, stack);
      rethrow;
    }
  }

  void _onEvent(RawSocketEvent event) {
    if (_terminated) {
      return;
    }
    try {
      if (event == RawSocketEvent.read) {
        if (supportsUnixFd) {
          var message = _socket.readMessage();
          if (message == null) {
            return;
          }
          _readBuffer.writeBytes(message.data);
          for (var control in message.controlMessages) {
            _readBuffer.addResourceHandles(control.extractHandles());
          }
        } else {
          var bytes = _socket.read();
          if (bytes == null) {
            return;
          }
          _readBuffer.writeBytes(bytes);
        }
        _drain();
      } else if (event == RawSocketEvent.write) {
        _writer.write();
      } else if (event == RawSocketEvent.closed ||
          event == RawSocketEvent.readClosed) {
        terminate();
      }
    } catch (error, stack) {
      terminate(error, stack);
    }
  }

  void _drain() {
    if (_draining) {
      return;
    }
    _draining = true;
    try {
      while (!_terminated) {
        if (_messages) {
          var start = _readBuffer.readOffset;
          var message = _readBuffer.readMessage();
          if (message == null) {
            _readBuffer.readOffset = start;
            return;
          }
          _readBuffer.flush();
          _onMessage(message);
        } else {
          var line = _readBuffer.readLine();
          if (line == null) {
            return;
          }
          // Flush before the callback can switch to binary framing, whose
          // alignment starts at the beginning of the first message.
          _readBuffer.flush();
          _onAuthLine(line);
        }
      }
    } finally {
      _draining = false;
    }
  }

  /// Notifies the owner before asynchronous subscription/socket cleanup.
  void terminate([Object? error, StackTrace? stackTrace]) {
    if (_terminated) {
      return;
    }
    _terminated = true;
    _error = error;
    _stackTrace = stackTrace;
    _writer.abort(
        error ?? StateError('D-Bus connection is closed'), stackTrace);
    try {
      _onClosed(error, stackTrace);
    } finally {
      unawaited(_closeSocket());
    }
  }

  Future<void> _closeSocket() async {
    try {
      try {
        await _subscription?.cancel();
      } finally {
        await _socket.close();
      }
      _closed.complete();
    } catch (error, stack) {
      _closed.completeError(error, stack);
    }
  }

  Future<void> close() {
    terminate();
    return _closed.future;
  }
}
