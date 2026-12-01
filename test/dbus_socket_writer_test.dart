import 'dart:async';
import 'dart:io';

import 'package:dbus/src/dbus_socket_writer.dart';
import 'package:test/test.dart';

class _Socket implements RawSocket {
  final limits = <int>[];
  final bytes = <int>[];
  final controls = <SocketControlMessage>[];
  bool writesEnabled = false;
  Object? error;
  Completer<void>? _nextWritable;

  Future<void> get writable => writesEnabled
      ? Future.value()
      : (_nextWritable ??= Completer<void>()).future;

  void ready(DBusSocketWriter writer) {
    expect(writesEnabled, isTrue);
    writesEnabled = false;
    writer.write();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);

  @override
  set writeEventsEnabled(bool value) {
    writesEnabled = value;
    if (value) {
      _nextWritable?.complete();
      _nextWritable = null;
    }
  }

  @override
  int write(List<int> buffer, [int offset = 0, int? count]) {
    var error = this.error;
    if (error != null) {
      throw error;
    }
    count ??= buffer.length - offset;
    var limit = limits.isEmpty ? count : limits.removeAt(0);
    var written = limit < count ? limit : count;
    bytes.addAll(buffer.sublist(offset, offset + written));
    return written;
  }

  @override
  int sendMessage(List<SocketControlMessage> messages, List<int> data,
      [int offset = 0, int? count]) {
    var written = write(data, offset, count);
    if (written > 0) {
      controls.addAll(messages);
    }
    return written;
  }
}

class _ControlMessage implements SocketControlMessage {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  test('descriptor backpressure yields to the event loop before retrying',
      () async {
    var socket = _Socket()..limits.addAll(List.filled(1001, 0));
    var writer = DBusSocketWriter(socket);
    addTearDown(() => writer.abort(StateError('closed')));
    unawaited(writer.add([1], controlMessages: [_ControlMessage()]));
    unawaited(writer.add([2]));
    var events = 0;
    void staleReadiness() {
      if (socket.writesEnabled && events < 1000) {
        events++;
        socket.ready(writer);
        scheduleMicrotask(staleReadiness);
      }
    }

    var timer = Completer<int>();
    Timer.run(() => timer.complete(events));
    scheduleMicrotask(staleReadiness);
    expect(await timer.future, lessThan(1000));
    expect(socket.bytes, isEmpty);
    await socket.writable;
    socket.ready(writer);
    expect(socket.writesEnabled, isFalse);
  });

  test('abort cancels delayed descriptor readiness', () async {
    var socket = _Socket()..limits.add(0);
    var writer = DBusSocketWriter(socket);
    var sent = writer.add([1], controlMessages: [_ControlMessage()]);
    var error = StateError('closed');
    var failed = expectLater(sent, throwsA(same(error)));
    writer.abort(error);
    await failed;
    await Future<void>.delayed(Duration(milliseconds: 30));
    expect(socket.writesEnabled, isFalse);
    expect(socket.bytes, isEmpty);
    expect(socket.controls, isEmpty);
  });

  test('write readiness errors propagate and abort releases pending sends',
      () async {
    var socket = _Socket()..limits.add(1);
    var writer = DBusSocketWriter(socket);
    var first = writer.add([1, 2]);
    var second = writer.add([3]);
    var error = StateError('write failed');
    var failures = [
      expectLater(first, throwsA(same(error))),
      expectLater(second, throwsA(same(error)))
    ];
    socket.error = error;
    expect(() => socket.ready(writer), throwsA(same(error)));
    writer.abort(error);
    await Future.wait(failures);
    expect(socket.bytes, [1]);
    expect(socket.writesEnabled, isFalse);
  });

  test('send completion waits for every byte to be accepted', () async {
    var socket = _Socket()..limits.addAll([1, 0]);
    var writer = DBusSocketWriter(socket);
    var completed = false;
    var sent = writer.add([1, 2, 3]).then((_) => completed = true);
    await Future<void>.value();
    expect(completed, isFalse);
    socket.ready(writer);
    await Future<void>.value();
    expect(completed, isFalse);
    socket.ready(writer);
    await sent;
    expect(completed, isTrue);
    expect(socket.bytes, [1, 2, 3]);
  });

  test('abort fails every pending send with the terminal error', () async {
    var socket = _Socket()..limits.add(0);
    var writer = DBusSocketWriter(socket);
    var first = writer.add([1]);
    var second = writer.add([2]);
    var error = StateError('closed');
    var failures = [
      expectLater(first, throwsA(same(error))),
      expectLater(second, throwsA(same(error)))
    ];
    writer.abort(error);
    await Future.wait(failures);
    expect(socket.bytes, isEmpty);
    expect(socket.writesEnabled, isFalse);
  });

  test('partial and zero writes preserve bytes and FIFO until readiness', () {
    var socket = _Socket()..limits.addAll([2, 0, 1]);
    var writer = DBusSocketWriter(socket);
    writer.add([1, 2, 3, 4]);
    writer.add([5, 6]);
    expect(socket.bytes, [1, 2]);
    expect(socket.writesEnabled, isTrue);
    socket.ready(writer);
    expect(socket.bytes, [1, 2]);
    expect(socket.writesEnabled, isTrue);
    socket.ready(writer);
    expect(socket.bytes, [1, 2, 3]);
    socket.ready(writer);
    expect(socket.bytes, [1, 2, 3, 4, 5, 6]);
    expect(socket.writesEnabled, isFalse);
    writer.add([7]);
    expect(socket.bytes, [1, 2, 3, 4, 5, 6, 7]);
  });

  test('control messages survive zero and are sent once after progress',
      () async {
    var socket = _Socket()..limits.addAll([0, 1, 1]);
    var writer = DBusSocketWriter(socket);
    var control = _ControlMessage();
    var sent = writer.add([10, 11, 12], controlMessages: [control]);
    expect(socket.bytes, isEmpty);
    expect(socket.controls, isEmpty);
    await socket.writable;
    socket.ready(writer);
    expect(socket.bytes, [10]);
    expect(socket.controls, [control]);
    socket.ready(writer);
    socket.ready(writer);
    await sent;
    expect(socket.bytes, [10, 11, 12]);
    expect(socket.controls, [control]);
  });

  test('abort discards queued output and disables readiness', () {
    var socket = _Socket()..limits.add(1);
    var writer = DBusSocketWriter(socket);
    writer.add([1, 2]);
    writer.add([3]);
    writer.abort(StateError('closed'));
    writer.write();
    expect(socket.bytes, [1]);
    expect(socket.writesEnabled, isFalse);
    expect(() => writer.add([4]), throwsStateError);
  });

  test('queued descriptors stay attached to their message across FIFO writes',
      () async {
    var socket = _Socket()..limits.addAll([0, 3, 0, 1]);
    var writer = DBusSocketWriter(socket);
    var control = _ControlMessage();
    var first = writer.add([1, 2, 3]);
    var second = writer.add([4, 5], controlMessages: [control]);
    var third = writer.add([6]);
    expect(socket.bytes, isEmpty);
    socket.ready(writer);
    expect(socket.bytes, [1, 2, 3]);
    expect(socket.controls, isEmpty);
    await socket.writable;
    socket.ready(writer);
    expect(socket.bytes, [1, 2, 3, 4]);
    expect(socket.controls, [control]);
    socket.ready(writer);
    await Future.wait([first, second, third]);
    expect(socket.bytes, [1, 2, 3, 4, 5, 6]);
    expect(socket.controls, [control]);
    expect(socket.writesEnabled, isFalse);
  });
}
