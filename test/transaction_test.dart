@TestOn('vm')
library;

import 'dart:io';

import 'package:flatpak_dart/flatpak_dart.dart';
import 'package:test/test.dart';

void main() {
  group('TransactionProgress', () {
    test('progressLabel shows bytes-only when sizeKnown is false', () {
      const p = TransactionProgress(
        op: 'install',
        ref: 'app/org.gnome.Calculator/x86_64/stable',
        progressPercent: 0,
        bytesTransferred: 10 * 1024 * 1024,
        bytesTotal: 0,
        status: 'Downloading',
      );
      expect(p.sizeKnown, isFalse);
      expect(p.progressLabel, contains('%'));
      expect(p.progressLabel, contains('transferred'));
    });

    test('progressLabel shows percent when sizeKnown is true', () {
      const p = TransactionProgress(
        op: 'install',
        ref: 'app/org.gnome.Calculator/x86_64/stable',
        progressPercent: 45,
        bytesTransferred: 32 * 1024 * 1024,
        bytesTotal: 71 * 1024 * 1024,
        status: 'Downloading',
      );
      expect(p.sizeKnown, isTrue);
      expect(p.progressLabel, startsWith('45%'));
    });

    test('progressLabel formats GiB correctly', () {
      const p = TransactionProgress(
        op: 'install',
        ref: 'app/org.example.Large/x86_64/stable',
        progressPercent: 50,
        bytesTransferred: 2 * 1024 * 1024 * 1024,
        bytesTotal: 4 * 1024 * 1024 * 1024,
        status: 'Downloading',
      );
      expect(p.progressLabel, contains('GiB'));
    });

    test('progressLabel formats KiB for small values', () {
      const p = TransactionProgress(
        op: 'install',
        ref: 'app/org.example.Tiny/x86_64/stable',
        progressPercent: 0,
        bytesTransferred: 512 * 1024,
        bytesTotal: 0,
        status: 'Downloading',
      );
      expect(p.progressLabel, contains('KiB'));
    });

    test('toString includes op and ref name', () {
      const p = TransactionProgress(
        op: 'update',
        ref: 'app/org.gnome.Calculator/x86_64/stable',
        progressPercent: 80,
        bytesTransferred: 50 * 1024 * 1024,
        bytesTotal: 71 * 1024 * 1024,
        status: 'Downloading',
      );
      expect(p.toString(), contains('update'));
      expect(p.toString(), contains('Calculator'));
    });

    test('sizeKnown is false when bytesTotal is 0', () {
      const p = TransactionProgress(
        op: 'install',
        ref: '',
        progressPercent: 0,
        bytesTransferred: 0,
        bytesTotal: 0,
        status: '',
      );
      expect(p.sizeKnown, isFalse);
    });

    test('sizeKnown is true when bytesTotal > 0', () {
      const p = TransactionProgress(
        op: 'install',
        ref: '',
        progressPercent: 0,
        bytesTransferred: 0,
        bytesTotal: 1,
        status: '',
      );
      expect(p.sizeKnown, isTrue);
    });
  });

  group('FlatpakTransactionException', () {
    test('isAlreadyRunning matches lock-contention message', () {
      const e = FlatpakTransactionException('error: already running', ref: '');
      expect(e.isAlreadyRunning, isTrue);
    });

    test('isAlreadyRunning matches FLATPAK_ERROR_ALREADY_RUNNING', () {
      const e = FlatpakTransactionException(
        'FLATPAK_ERROR_ALREADY_RUNNING',
        ref: '',
      );
      expect(e.isAlreadyRunning, isTrue);
    });

    test('isAlreadyRunning false for other messages', () {
      const e = FlatpakTransactionException('network error', ref: '');
      expect(e.isAlreadyRunning, isFalse);
    });

    test('isCancelled matches cancellation message', () {
      const e = FlatpakTransactionException('Operation was cancelled', ref: '');
      expect(e.isCancelled, isTrue);
    });

    test('isCancelled false for other messages', () {
      const e = FlatpakTransactionException('some other error', ref: '');
      expect(e.isCancelled, isFalse);
    });

    test('toString includes type name and message', () {
      const e = FlatpakTransactionException('test error', ref: 'app/x');
      expect(e.toString(), contains('FlatpakTransactionException'));
      expect(e.toString(), contains('test error'));
    });
  });

  group('FlatpakException hierarchy', () {
    test('FlatpakPermissionException is a FlatpakException', () {
      const e = FlatpakPermissionException('denied');
      expect(e, isA<FlatpakException>());
      expect(e.message, 'denied');
    });

    test('FlatpakServiceUnavailableException is a FlatpakException', () {
      const e = FlatpakServiceUnavailableException('no agent');
      expect(e, isA<FlatpakException>());
    });

    test('FlatpakNotFoundException is a FlatpakException', () {
      const e = FlatpakNotFoundException('not found');
      expect(e, isA<FlatpakException>());
    });

    test('FlatpakRemoteException is a FlatpakException', () {
      const e = FlatpakRemoteException('remote error');
      expect(e, isA<FlatpakException>());
    });
  });

  group('An installation that cannot be opened', () {
    late Directory dir;
    late FlatpakClient client;
    setUp(() {
      dir = Directory.systemTemp.createTempSync('flatpak_dart_');
      Directory('${dir.path}/repo').createSync();
      File('${dir.path}/repo/config').writeAsStringSync('garbage\n');
      client = FlatpakClient.at(dir.path);
    });
    tearDown(() async {
      await client.close();
      dir.deleteSync(recursive: true);
    });

    const ref = 'app/org.a.A/x86_64/stable';
    final operations = <String, FlatpakTransaction Function()>{
      'install': () => client.install('none', ref),
      'update': () => client.update(ref: ref),
      'uninstall': () => client.uninstall(ref),
      'installBundle': () => client.installBundle('/nonexistent.flatpak'),
      'transaction': () => client
          .transaction()
          .addInstall('none', ref)
          .addUninstall(ref)
          .submit(),
    };
    operations.forEach((name, run) {
      test('$name fails instead of crashing', () async {
        final tx = run();
        tx.cancel();
        await expectLater(
          tx.result,
          throwsA(isA<FlatpakTransactionException>()),
        );
      });
    });
  });

  group('A transaction with a ref that fails', () {
    late Directory dir;
    late FlatpakClient client;
    String runtime(String name) => 'runtime/org.x.$name/x86_64/master';
    String app(String name) => 'app/org.x.$name/x86_64/master';

    // Exports an app, or a runtime if it has no [needs], to a local repository.
    void export(String name, {String? needs}) {
      final build = '${dir.path}/build/$name';
      Directory('$build/files').createSync(recursive: true);
      Directory(needs == null ? '$build/usr' : '$build/export').createSync();
      File('$build/files/$name').writeAsStringSync('content of $name');
      final uses = 'org.x.${needs ?? name}/x86_64/master';
      File('$build/metadata').writeAsStringSync(
        '[${needs == null ? 'Runtime' : 'Application'}]\n'
        'name=org.x.$name\nruntime=$uses\nsdk=$uses\n',
      );
      final result = Process.runSync('flatpak', [
        'build-export',
        if (needs == null) ...['--runtime', '--files=files'],
        '--arch=x86_64',
        '${dir.path}/repo',
        build,
        'master',
      ]);
      expect(result.exitCode, 0, reason: '${result.stderr}');
    }

    Set<String> files() => Directory('${dir.path}/repo/objects')
        .listSync(recursive: true)
        .map((e) => e.path)
        .where((p) => p.endsWith('.filez'))
        .toSet();

    setUp(() async {
      dir = Directory.systemTemp.createTempSync('flatpak_dart_');
      export('Good');
      export('Other');
      final before = files();
      export('Broken');
      for (final path in files().difference(before)) {
        File(path).deleteSync();
      }
      export('NeedsBroken', needs: 'Broken');
      export('NeedsMissing', needs: 'Missing');

      Directory('${dir.path}/installation').createSync();
      client = FlatpakClient.at('${dir.path}/installation');
      await client.remotes.add(
        'test',
        FlatpakRemoteConfig(url: 'file://${dir.path}/repo', gpgVerify: false),
      );
    });
    tearDown(() async {
      await client.close();
      dir.deleteSync(recursive: true);
    });

    // Installs the refs and returns the failure. A transaction that worked
    // has none.
    Future<FlatpakTransactionException?> install(
      List<String> refs, {
      bool continueOnError = true,
    }) async {
      final tx = client.transaction(continueOnError: continueOnError);
      for (final ref in refs) {
        tx.addInstall('test', ref);
      }
      try {
        await tx.submit().result;
        return null;
      } on FlatpakTransactionException catch (e) {
        return e;
      }
    }

    bool installed(String ref) =>
        Link('${dir.path}/installation/$ref/active').existsSync();

    for (final (name, bad) in [
      ('cannot be downloaded', runtime('Broken')),
      ('is not in the remote', runtime('Missing')),
      ('needs a runtime that is not there', app('NeedsMissing')),
    ]) {
      test('does the others when one $name', () async {
        final e = await install([runtime('Good'), bad, runtime('Other')]);
        expect(e!.failures.map((f) => f.ref), [bad]);
        expect(e.failures.single.message, e.message);
        expect(installed(runtime('Good')), isTrue);
        expect(installed(runtime('Other')), isTrue);
        expect(installed(bad), isFalse);
      });
    }

    test('names an app whose runtime failed', () async {
      final e = await install([app('NeedsBroken'), runtime('Good')]);
      expect(e!.failures.map((f) => f.ref), [
        runtime('Broken'),
        app('NeedsBroken'),
      ]);
      expect(e.message, startsWith('2 refs failed'));
      expect(installed(runtime('Good')), isTrue);
    });

    test('reports each of them when all fail', () async {
      final bad = [runtime('Missing'), app('NeedsMissing')];
      final e = await install(bad);
      expect(e!.failures.map((f) => f.ref), bad);
    });

    test('succeeds when nothing fails', () async {
      expect(await install([runtime('Good'), runtime('Other')]), isNull);
      expect(installed(runtime('Good')), isTrue);
      expect(installed(runtime('Other')), isTrue);
    });

    test('does nothing by default when one cannot be added', () async {
      expect(await install([runtime('Other')]), isNull);
      for (final refs in [
        [runtime('Good'), runtime('Other')],
        [runtime('Other'), runtime('Good')],
      ]) {
        final e = await install(refs, continueOnError: false);
        expect(e!.message, contains('already installed'));
        // The next transaction waits for whatever is left of the last one.
        await install([runtime('Missing')]);
        expect(installed(runtime('Good')), isFalse);
      }
    });

    test('stops at the first one by default', () async {
      final e = await install([
        runtime('Broken'),
        runtime('Good'),
      ], continueOnError: false);
      expect(e!.failures, isEmpty);
      expect(installed(runtime('Good')), isFalse);
    });
  });
}
