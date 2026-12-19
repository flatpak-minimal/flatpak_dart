// Lookups that overlap with each other, with close(), and with a new catalog.
@TestOn('vm')
library;

import 'dart:io';

import 'package:flatpak_dart/src/appstream/catalog.dart';
import 'package:flatpak_dart/src/arch.dart';
import 'package:flatpak_dart/src/installation.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  late Directory base;
  late FlatpakAppStream appStream;

  // As flatpak deploys a catalog: a new directory, then the `active` link.
  void deploy(String name) {
    final dir = Directory(
      p.join(base.path, 'appstream', 'remote', hostFlatpakArch!, name),
    )..createSync(recursive: true);
    final components = [
      for (var i = 0; i < 200; i++)
        '<component type="desktop"><id>app$i</id><name>$name $i</name>'
            '<summary>s</summary></component>',
    ].join();
    File(p.join(dir.path, 'appstream.xml')).writeAsStringSync(
      '<?xml version="1.0"?><components version="0.8">$components</components>',
    );
    final active = Link(p.join(dir.parent.path, 'active'));
    if (active.existsSync()) active.deleteSync();
    active.createSync(name);
  }

  // Lets a lookup get as far as its first queries. With the catalog open, a
  // lookup is done before the next timer fires.
  Future<void> started() async {
    for (var i = 0; i < 20; i++) {
      await Future<void>.value();
    }
  }

  final ids = [for (var i = 0; i < 200; i++) 'app$i'];
  Future<String?> nameOf(String id) async =>
      (await appStream.componentDetail(id, remote: 'remote'))?.component.name;

  setUp(() {
    base = Directory.systemTemp.createTempSync('fp_concurrent_');
    appStream = FlatpakAppStream(FlatpakInstallation(base.path), base.path);
    deploy('old');
  });
  tearDown(() async {
    await appStream.close();
    base.deleteSync(recursive: true);
  });

  test('lookups started together share the first read', () async {
    expect(await Future.wait(ids.take(20).map(nameOf)), [
      for (var i = 0; i < 20; i++) 'old $i',
    ]);
  });

  test('close() waits for a running lookup', () async {
    await nameOf('app0');
    var done = false;
    final lookup = appStream
        .componentDetails(ids, remote: 'remote')
        .whenComplete(() => done = true);
    await started();
    expect(done, isFalse);
    await appStream.close();
    expect(done, isTrue);
    expect(await lookup, hasLength(200));
  });

  test('a lookup works while close() is waiting', () async {
    final first = appStream.componentDetails(ids, remote: 'remote');
    await started();
    final closing = appStream.close();
    expect(await nameOf('app1'), 'old 1');
    await closing;
    expect(await first, hasLength(200));
  });

  test('a new catalog does not break a running lookup', () async {
    await nameOf('app0');
    final lookup = appStream.componentDetails(ids, remote: 'remote');
    await started();
    deploy('new');
    expect(await nameOf('app1'), 'new 1');
    final found = await lookup;
    expect(found, hasLength(200));
    expect(found['app199']!.component.name, 'old 199');
  });

  test('a catalog replaced while it is read is read again', () async {
    final first = nameOf('app1');
    await started();
    deploy('new');
    await first;
    expect(await nameOf('app1'), 'new 1');
  });
}
