import 'dart:async';
import 'dart:collection';
import 'dart:io';

class _PendingWrite {
  final List<int> data;
  List<SocketControlMessage> controlMessages;
  var offset = 0;
  final completer = Completer<void>();

  _PendingWrite(this.data, this.controlMessages) {
    completer.future.ignore();
  }
}

/// Retains outgoing bytes until the socket accepts them, in FIFO order.
class DBusSocketWriter {
  final RawSocket _socket;
  final _pending = Queue<_PendingWrite>();
  var _aborted = false;
  Timer? _descriptorRetry;

  DBusSocketWriter(this._socket) {
    _socket.writeEventsEnabled = false;
  }

  Future<void> add(List<int> data,
      {List<SocketControlMessage> controlMessages = const []}) {
    if (_aborted) {
      throw StateError('Socket writer has been aborted');
    }
    if (data.isEmpty) {
      return Future.value();
    }
    var pending = _PendingWrite(data, controlMessages);
    _pending.add(pending);
    if (_pending.length == 1) {
      write();
    }
    return pending.completer.future;
  }

  /// Resumes output after a one-shot socket write event.
  void write() {
    if (_aborted || _descriptorRetry != null) {
      return;
    }
    _socket.writeEventsEnabled = false;
    while (_pending.isNotEmpty) {
      var pending = _pending.first;
      var count = pending.data.length - pending.offset;
      var written = pending.controlMessages.isEmpty
          ? _socket.write(pending.data, pending.offset, count)
          : _socket.sendMessage(
              pending.controlMessages, pending.data, pending.offset, count);
      pending.offset += written;
      if (written > 0) {
        pending.controlMessages = const [];
      }
      if (pending.offset < pending.data.length) {
        if (written == 0 && pending.controlMessages.isNotEmpty) {
          // sendMessage can leave Dart's cached writeAvailable flag set after
          // EAGAIN. Immediate rearming then spins on microtask write events.
          _descriptorRetry = Timer(Duration(milliseconds: 10), () {
            _descriptorRetry = null;
            if (!_aborted) {
              _socket.writeEventsEnabled = true;
            }
          });
        } else {
          _socket.writeEventsEnabled = true;
        }
        return;
      }
      _pending.removeFirst();
      pending.completer.complete();
    }
  }

  void abort(Object error, [StackTrace? stackTrace]) {
    _aborted = true;
    _descriptorRetry?.cancel();
    _descriptorRetry = null;
    for (var pending in _pending) {
      pending.completer.completeError(error, stackTrace);
    }
    _pending.clear();
    _socket.writeEventsEnabled = false;
  }
}
