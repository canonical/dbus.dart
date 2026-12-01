import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dbus/src/dbus_connection.dart';
import 'package:dbus/src/dbus_message.dart';
import 'package:dbus/src/dbus_read_buffer.dart';
import 'package:dbus/src/dbus_value.dart';
import 'package:dbus/src/dbus_write_buffer.dart';
import 'package:test/test.dart';

class _Socket implements RawSocket {
  final InternetAddress? _address;
  final events = StreamController<RawSocketEvent>(sync: true);
  final incoming = <Uint8List>[];
  final bytes = <int>[];
  final limits = <int>[];
  var closes = 0;
  Object? writeError;
  @override
  bool writeEventsEnabled = false;

  @override
  InternetAddress get address => _address ?? InternetAddress.loopbackIPv4;

  _Socket([this._address]);

  void receive(List<int> bytes) {
    incoming.add(Uint8List.fromList(bytes));
    events.add(RawSocketEvent.read);
  }

  @override
  StreamSubscription<RawSocketEvent> listen(
      void Function(RawSocketEvent)? onData,
      {Function? onError,
      void Function()? onDone,
      bool? cancelOnError}) {
    return events.stream.listen(onData,
        onError: onError, onDone: onDone, cancelOnError: cancelOnError);
  }

  @override
  Uint8List? read([int? len]) => incoming.isEmpty ? null : incoming.removeAt(0);

  @override
  int write(List<int> data, [int offset = 0, int? count]) {
    if (writeError != null) {
      throw writeError!;
    }
    count ??= data.length - offset;
    var limit = limits.isEmpty ? count : limits.removeAt(0);
    var written = limit < count ? limit : count;
    bytes.addAll(data.sublist(offset, offset + written));
    return written;
  }

  @override
  Future<RawSocket> close() async {
    closes++;
    return this;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Handle implements ResourceHandle {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

List<int> _messageBytes() {
  var buffer = DBusWriteBuffer();
  buffer.writeMessage(DBusMessage(DBusMessageType.methodReturn,
      serial: 42, replySerial: 7, values: [DBusString('hello')]));
  return buffer.data;
}

void main() {
  late _Socket socket;
  late DBusConnection connection;
  late List<String> lines;
  late List<DBusMessage> messages;
  late List<Object?> errors;
  late List<StackTrace?> stacks;

  setUp(() {
    socket = _Socket();
    lines = [];
    messages = [];
    errors = [];
    stacks = [];
    connection = DBusConnection(socket,
        onAuthLine: lines.add,
        onMessage: messages.add, onClosed: (error, stack) {
      errors.add(error);
      stacks.add(stack);
    });
  });
  tearDown(() async {
    await connection.close();
    await socket.events.close();
  });

  test('fragmented authentication lines retain incomplete bytes', () {
    socket.receive(utf8.encode('OK ab'));
    expect(lines, isEmpty);
    socket.receive(utf8.encode('cd\r'));
    expect(lines, isEmpty);
    socket.receive(utf8.encode('\nNEXT\r\n'));
    expect(lines, ['OK abcd', 'NEXT']);
  });

  test('fragmented messages retain the whole incomplete frame', () {
    connection.beginMessages(unixFdNegotiated: false);
    var bytes = _messageBytes();
    for (var byte in bytes.take(bytes.length - 1)) {
      socket.receive([byte]);
      expect(messages, isEmpty);
    }
    socket.receive([bytes.last]);
    expect(messages.single.serial, 42);
    expect(messages.single.replySerial, 7);
    expect(messages.single.values, [DBusString('hello')]);
  });

  test('BEGIN callback switches mode without duplicate or stranded bytes',
      () async {
    await connection.close();
    await socket.events.close();
    socket = _Socket();
    connection = DBusConnection(socket, onAuthLine: (line) {
      lines.add(line);
      connection.beginMessages(unixFdNegotiated: false);
    }, onMessage: messages.add, onClosed: (error, stack) {});
    socket.receive([...utf8.encode('BEGIN\r\n'), ..._messageBytes()]);
    expect(lines, ['BEGIN']);
    expect(messages.single.serial, 42);
  });

  test('asynchronous mode switch drains already buffered binary bytes', () {
    socket.receive([...utf8.encode('OK\r\n'), ..._messageBytes()]);
    expect(lines, ['OK']);
    expect(messages, isEmpty);
    connection.beginMessages(unixFdNegotiated: false);
    expect(messages.single.values, [DBusString('hello')]);
  });

  test('partial auth and message writes preserve FIFO and completion',
      () async {
    socket.limits.addAll([2, 0]);
    var authDone = false;
    var auth = connection.sendAuthLine('BEGIN').then((_) => authDone = true);
    connection.beginMessages(unixFdNegotiated: false);
    var sent = connection.sendMessage(DBusMessage(DBusMessageType.methodReturn,
        serial: 15, replySerial: 3, values: [DBusUint32(123)]));
    await Future<void>.value();
    expect(socket.bytes, utf8.encode('BE'));
    expect(authDone, isFalse);
    socket.events.add(RawSocketEvent.write);
    expect(authDone, isFalse);
    socket.events.add(RawSocketEvent.write);
    await Future.wait([auth, sent]);
    expect(socket.bytes.take(7), utf8.encode('BEGIN\r\n'));
    var buffer = DBusReadBuffer()
      ..writeBytes(Uint8List.fromList(socket.bytes.sublist(7)));
    var message = buffer.readMessage()!;
    expect(message.serial, 15);
    expect(message.replySerial, 3);
    expect(message.values, [DBusUint32(123)]);
    expect(buffer.remaining, 0);
  });

  for (var event in [RawSocketEvent.readClosed, RawSocketEvent.closed]) {
    test('$event aborts output and notifies closure only once', () async {
      socket.limits.add(0);
      var failed =
          expectLater(connection.sendAuthLine('AUTH'), throwsA(anything));
      socket.events.add(event);
      socket.events.add(event);
      await failed;
      await connection.close();
      await connection.close();
      expect(errors, [null]);
      expect(socket.closes, 1);
      await expectLater(connection.sendAuthLine('AUTH'), throwsA(anything));
    });
  }

  test('socket error preserves error and stack for queued output', () async {
    socket.limits.add(0);
    var error = StateError('read failed');
    var stack = StackTrace.current;
    var failed =
        expectLater(connection.sendAuthLine('AUTH'), throwsA(same(error)));
    socket.events.addError(error, stack);
    await failed;
    expect(errors, [same(error)]);
    expect(stacks.single, same(stack));
  });

  test('stream completion aborts pending output and notifies closure',
      () async {
    socket.limits.add(0);
    var failed =
        expectLater(connection.sendAuthLine('AUTH'), throwsA(anything));
    await socket.events.close();
    await failed;
    expect(errors, [null]);
  });

  test('immediate write error preserves failure and closes the transport',
      () async {
    var error = StateError('write failed');
    socket.writeError = error;
    await expectLater(connection.sendAuthLine('AUTH'), throwsA(same(error)));
    expect(errors, [same(error)]);
    await connection.close();
    expect(socket.closes, 1);
  });

  test('messages before authentication write no bytes and leave auth usable',
      () async {
    await expectLater(
        connection.sendMessage(DBusMessage(DBusMessageType.signal)),
        throwsA(isA<StateError>()));
    expect(socket.bytes, isEmpty);
    expect(errors, isEmpty);
    await connection.sendAuthLine('AUTH');
    expect(socket.bytes, utf8.encode('AUTH\r\n'));
  });

  test('write readiness error terminates all queued sends', () async {
    socket.limits.add(0);
    var error = StateError('write failed');
    var failures = [
      expectLater(connection.sendAuthLine('ONE'), throwsA(same(error))),
      expectLater(connection.sendAuthLine('TWO'), throwsA(same(error)))
    ];
    socket.writeError = error;
    socket.events.add(RawSocketEvent.write);
    await Future.wait(failures);
    expect(errors, [same(error)]);
    expect(socket.bytes, isEmpty);
  });

  test('parser errors terminate and abort queued output', () async {
    socket.limits.add(0);
    var failed =
        expectLater(connection.sendAuthLine('AUTH'), throwsA(anything));
    connection.beginMessages(unixFdNegotiated: false);
    socket.receive(List.filled(16, 0));
    await failed;
    expect(errors.single, isNotNull);
    expect(messages, isEmpty);
  });

  test('explicit close aborts output, is awaitable and rejects later messages',
      () async {
    socket.limits.add(0);
    var failed =
        expectLater(connection.sendAuthLine('AUTH'), throwsA(anything));
    await Future.wait([connection.close(), connection.close(), failed]);
    expect(socket.closes, 1);
    expect(errors, [null]);
    await expectLater(
        connection.sendMessage(DBusMessage(DBusMessageType.signal)),
        throwsA(anything));
  });

  test('unsupported descriptors write no bytes and leave TCP usable', () async {
    expect(connection.supportsUnixFd, isFalse);
    connection.beginMessages(unixFdNegotiated: true);
    await expectLater(
        connection.sendMessage(DBusMessage(DBusMessageType.methodReturn,
            values: [DBusUnixFd(_Handle())])),
        throwsA(isA<UnsupportedError>()));
    expect(socket.bytes, isEmpty);
    expect(errors, isEmpty);
    await connection.sendMessage(
        DBusMessage(DBusMessageType.methodReturn, serial: 42, replySerial: 7));
    expect(socket.bytes, isNotEmpty);
  });

  test('Unix descriptor capability still requires completed negotiation',
      () async {
    await connection.close();
    await socket.events.close();
    socket = _Socket(
        InternetAddress('/tmp/dbus-test', type: InternetAddressType.unix));
    connection = DBusConnection(socket,
        onAuthLine: lines.add,
        onMessage: messages.add,
        onClosed: (error, stack) => errors.add(error));
    expect(connection.supportsUnixFd,
        Platform.isLinux || Platform.isMacOS || Platform.isIOS);
    connection.beginMessages(unixFdNegotiated: false);
    await expectLater(
        connection.sendMessage(DBusMessage(DBusMessageType.methodReturn,
            values: [DBusUnixFd(_Handle())])),
        throwsA(isA<UnsupportedError>()));
    expect(socket.bytes, isEmpty);
    await connection.sendMessage(
        DBusMessage(DBusMessageType.methodReturn, serial: 42, replySerial: 7));
    expect(socket.bytes, isNotEmpty);
  });
}
