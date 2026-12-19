@TestOn('vm')
library;

import 'dart:io';

import 'package:test/test.dart';

import '../hook/build.dart';

void main() {
  late Directory tmp;
  late String buildDir;
  late String v1;
  late String v2;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('build_hook_');
    String dir(String name) =>
        '${(Directory('${tmp.path}/$name')..createSync()).path}/';
    buildDir = dir('build');
    v1 = dir('package-1');
    v2 = dir('package-2');
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  // CMake writes the path without a trailing slash.
  void configureFor(
    String source,
  ) => File('${buildDir}CMakeCache.txt').writeAsStringSync(
    'CMAKE_GENERATOR:INTERNAL=Ninja\n'
    'CMAKE_HOME_DIRECTORY:INTERNAL=${source.substring(0, source.length - 1)}\n',
  );

  test('a folder that was never configured', () {
    expect(isConfiguredFor(buildDir, v1), isFalse);
  });

  test('the same sources', () {
    configureFor(v1);
    expect(isConfiguredFor(buildDir, v1), isTrue);
  });

  test('another version of the package', () {
    configureFor(v1);
    expect(isConfiguredFor(buildDir, v2), isFalse);
  });

  test('the previous version is gone', () {
    configureFor(v1);
    Directory(v1).deleteSync();
    expect(isConfiguredFor(buildDir, v2), isFalse);
  });
}
