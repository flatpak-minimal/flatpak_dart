// Flatpak-specific glue over the appstream_dart engine: locate a remote's
// downloaded catalog, trigger a refresh, resolve installed-app icons, and
// delegate parsing/querying to appstream_dart.

import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:appstream_dart/appstream.dart';
import 'package:path/path.dart' as p;

import '../application.dart';
import '../exceptions.dart';
import '../installation.dart';
import '../arch.dart';
import '../installation_paths.dart';
import 'catalog_cache.dart';
import 'installed_icons.dart';

class FlatpakAppStream {
  FlatpakAppStream(
    this._installation,
    this.installationPath, {
    this.archPolicy = ArchPolicy.compatible,
    Set<String>? executableArches,
    String? hostArch,
    ArchSupportCache? archSupport,
  }) : _executableArches = executableArches,
       _hostArch = hostArch,
       _archSupport = archSupport ?? ArchSupportCache();

  /// Build for a named installation (`user` / `system` / absolute path).
  factory FlatpakAppStream.forName(
    FlatpakInstallation installation, {
    ArchPolicy archPolicy = ArchPolicy.compatible,
    Set<String>? executableArches,
    String? hostArch,
    ArchSupportCache? archSupport,
  }) => FlatpakAppStream(
    installation,
    installationPathFor(installation.name),
    archPolicy: archPolicy,
    executableArches: executableArches,
    hostArch: hostArch,
    archSupport: archSupport,
  );

  /// Overrides binfmt_misc detection. Null means "ask the kernel", which is
  /// what production does; a test supplies a set so the emulated policy does
  /// not depend on whether the machine running the tests has qemu installed.
  final Set<String>? _executableArches;

  /// Caches binfmt_misc scans across the many per-app queries a list view
  /// makes. Drop it with [refreshArchSupport] when emulation may have changed.
  final ArchSupportCache _archSupport;

  /// Overrides the detected host architecture. Null means "ask uname". Lets a
  /// test check how an aarch64 machine behaves without being one — the
  /// alternative is trusting that CI happens to run on both, which is how the
  /// architecture assumptions in this file's own tests went unnoticed.
  final String? _hostArch;

  final FlatpakInstallation _installation;

  /// How far beyond the host architecture to look for runnable apps.
  ///
  /// Defaults to [ArchPolicy.compatible] — the host architecture and the ones
  /// it runs natively. [ArchPolicy.emulated] additionally surfaces
  /// architectures the kernel can execute through binfmt_misc *and* that have a
  /// catalog on this machine; a registration with nothing to run never appears.
  ///
  /// Mutable, and read on each query rather than captured at construction, so
  /// changing it takes effect without rebuilding and losing the open catalogs.
  ArchPolicy archPolicy;

  /// Base directory of the flatpak installation whose `appstream/` subtree
  /// holds the downloaded per-remote catalogs.
  final String installationPath;

  /// Open catalog databases, keyed by cache key. Opening SQLite per lookup
  /// dominates the cost of resolving metadata for a list of apps.
  final _openCatalogs = <String, _OpenCatalog>{};

  static bool _initialized = false;

  static void _ensureInitialized() {
    if (_initialized) return;
    Appstream.initialize();
    _initialized = true;
  }

  // ── Catalog location ─────────────────────────────────────────────────────

  /// Resolve the on-disk AppStream catalog file for [remote].
  ///
  /// Two layouts occur in the wild and both are searched, `active/` first:
  /// flatpak's `appstream2` deploy puts the catalog under an `active` symlink
  /// pointing at the current commit, while the older `appstream` deploy writes
  /// it straight into the architecture directory. A host can have one remote of
  /// each — Flathub on the new layout, a distribution remote on the old one —
  /// so looking only under `active/` reports a downloaded catalog as missing.
  ///
  /// Prefers the uncompressed `appstream.xml`, falling back to `appstream.xml.gz`.
  /// When [arch] is empty the most preferred architecture [archPolicy] allows
  /// *and* that has a catalog downloaded is used. Returns `null` when no
  /// catalog this machine could run has been downloaded.
  String? catalogPath(String remote, {String arch = ''}) {
    if (arch.isNotEmpty) return _catalogFileFor(remote, arch);
    for (final candidate in usableArches(remote)) {
      final path = _catalogFileFor(remote, candidate);
      if (path != null) return path;
    }
    return null;
  }

  String? _catalogFileFor(String remote, String arch) {
    final archDir = p.join(installationPath, 'appstream', remote, arch);
    for (final dir in [p.join(archDir, 'active'), archDir]) {
      for (final name in const ['appstream.xml', 'appstream.xml.gz']) {
        final f = p.join(dir, name);
        if (File(f).existsSync()) return f;
      }
    }
    return null;
  }

  /// Architectures [remote] has a catalog for that this machine can run,
  /// most preferred first.
  ///
  /// This is the intersection that makes emulation detection trustworthy: the
  /// kernel here advertises 31 binfmt_misc architectures, while Flathub
  /// publishes apps for two. Only architectures on both sides of that
  /// intersection are ever offered.
  ///
  /// An architecture directory that [archPolicy] does not allow is skipped
  /// even when a catalog is sitting in it — a downloaded x86_64 catalog must
  /// not turn into x86_64 apps on an aarch64 machine.
  List<String> usableArches(String remote) {
    final present = downloadedArches(remote);
    final candidates = candidateArches(
      archPolicy,
      hostArch: _hostArch,
      executableArches: _executableArches ?? _archSupport.executableArches(),
    );
    return [
      for (final a in candidates)
        if (present.contains(a)) a,
    ];
  }

  /// Whether this machine can run [arch] under [archPolicy].
  ///
  /// Unlike [usableArches] this does not require a downloaded catalog: an
  /// already-installed app needs no catalog to launch.
  bool canRunArch(String arch) => candidateArches(
    archPolicy,
    hostArch: _hostArch,
    executableArches: _executableArches ?? _archSupport.executableArches(),
  ).contains(arch);

  /// Forgets what the kernel said about emulation, so the next query asks
  /// again. Call after installing or removing an emulator, or when a user has
  /// toggled one — nothing about binfmt_misc can be watched cheaply enough to
  /// notice on its own.
  void refreshArchSupport() => _archSupport.invalidate();

  /// Architecture directories present under [remote], whatever they are.
  Set<String> downloadedArches(String remote) {
    final dir = Directory(p.join(installationPath, 'appstream', remote));
    if (!dir.existsSync()) return const {};
    try {
      return dir
          .listSync()
          .whereType<Directory>()
          .map((d) => p.basename(d.path))
          .toSet();
    } catch (_) {
      return const {};
    }
  }

  // ── Catalog refresh ──────────────────────────────────────────────────────

  /// Refresh [remote]'s AppStream catalog (native `update_appstream_sync`).
  /// Empty [arch] refreshes the default architecture.
  ///
  /// Lookups can run meanwhile. They read the previous catalog until the new
  /// one is on disk; the first lookup after that parses it.
  Future<void> refresh(String remote, {String arch = ''}) async {
    await _installation.refreshAppstream(remote, arch: arch);
  }

  // ── Component metadata (delegated to appstream_dart) ─────────────────────

  /// Full metadata for [appId] — icons, screenshots, releases, categories,
  /// keywords, languages, urls — from the remote catalog.
  ///
  /// When [remote] is empty every configured remote's catalog is searched.
  /// Returns `null` if no catalog lists [appId]. [language] selects the
  /// translation locale (empty = source strings).
  ///
  /// The descriptions of the component and its releases are HTML. To show one
  /// as plain text, remove the tags and then decode `&lt;`, `&gt;`, `&quot;`
  /// and, last, `&amp;`.
  Future<ComponentDetail?> componentDetail(
    String appId, {
    String remote = '',
    String arch = '',
    String language = '',
  }) async {
    for (final r in await _remoteNames(remote)) {
      final detail = await _withCatalog(
        r,
        arch: arch,
        language: language,
        (db) => db.getComponentDetail(appId),
      );
      if (detail != null) return detail;
    }
    return null;
  }

  /// Metadata for several apps in one pass, keyed by app id. Reuses each
  /// catalog across the whole batch instead of reopening it per app.
  Future<Map<String, ComponentDetail>> componentDetails(
    Iterable<String> appIds, {
    String remote = '',
    String arch = '',
    String language = '',
  }) async {
    final pending = appIds.toSet();
    final out = <String, ComponentDetail>{};

    for (final r in await _remoteNames(remote)) {
      if (pending.isEmpty) break;
      await _withCatalog(r, arch: arch, language: language, (db) async {
        for (final appId in pending.toList()) {
          final detail = await db.getComponentDetail(appId);
          if (detail != null) {
            out[appId] = detail;
            pending.remove(appId);
          }
        }
      });
    }
    return out;
  }

  Future<List<String>> _remoteNames(String remote) async {
    if (remote.isNotEmpty) return [remote];
    final remotes = await _installation.listRemotes();
    return [for (final r in remotes) r.name];
  }

  /// Runs [action] on the SQLite catalog for [remote], parsing it first when
  /// needed. Returns `null` when [remote] has no downloaded catalog.
  ///
  /// The database stays open until [action] is done, even if the catalog is
  /// replaced or [close] is called meanwhile.
  Future<T?> _withCatalog<T>(
    String remote,
    Future<T?> Function(CatalogDatabase db) action, {
    String arch = '',
    String language = '',
  }) async {
    // No await before acquire(): the catalog must not be retired in between.
    final catalog = _openCatalog(remote, arch: arch, language: language);
    if (catalog == null) return null;
    catalog.acquire();
    try {
      return await action(await catalog.database);
    } finally {
      catalog.release();
    }
  }

  /// The open catalog for [remote], or a new one when none is open or the file
  /// on disk is no longer the one it was built from.
  ///
  /// Deliberately synchronous: a second caller for the same key cannot
  /// interleave between the cache miss and the entry being installed, so
  /// concurrent lookups join one build.
  _OpenCatalog? _openCatalog(
    String remote, {
    String arch = '',
    String language = '',
  }) {
    final xmlOrGz = catalogPath(remote, arch: arch);
    if (xmlOrGz == null) return null;

    final key = catalogCacheKey(
      installationName: _installation.name,
      remote: remote,
      arch: arch,
      language: language,
    );
    final source = catalogSourceStamp(xmlOrGz);

    final cached = _openCatalogs[key];
    if (cached != null &&
        !cached.retired &&
        source != null &&
        cached.source == source) {
      return cached;
    }

    final opening = _OpenCatalog(
      source,
      _buildAndOpen(
        remote: remote,
        key: key,
        dbPath: _dbPathFor(key),
        xmlOrGz: xmlOrGz,
        source: source,
        language: language,
        superseded: cached,
      ),
    );
    _openCatalogs[key] = opening;
    // A failed build must not stay memoised, or every later lookup replays the
    // same error. Guarded by identity so a newer entry is never evicted.
    unawaited(
      opening.database.then<void>(
        (_) {},
        onError: (Object _, StackTrace _) {
          if (identical(_openCatalogs[key], opening)) {
            _openCatalogs.remove(key);
          }
        },
      ),
    );
    return opening;
  }

  Future<CatalogDatabase> _buildAndOpen({
    required String remote,
    required String key,
    required String dbPath,
    required String xmlOrGz,
    required String? source,
    required String language,
    required _OpenCatalog? superseded,
  }) async {
    // Both use the same database file, so the old one has to be closed first.
    await superseded?.retire();

    _ensureInitialized();

    if (catalogNeedsRebuild(dbPath, xmlOrGz)) {
      final xmlPath = await _materializeXml(
        xmlOrGz,
        p.join(_cacheDir.path, '$key.xml'),
      );
      final dbFile = File(dbPath);
      if (dbFile.existsSync()) dbFile.deleteSync();
      try {
        await for (final event in Appstream.parseToSqlite(
          xmlPath: xmlPath,
          dbPath: dbPath,
          language: language,
        )) {
          if (event is ParseFailed) {
            throw StateError(
              'AppStream parse failed for $remote: ${event.message}',
            );
          }
          if (event is ParseDone) break;
        }
      } finally {
        // The decompressed intermediate is only an input to the parse; a
        // Flathub catalog is tens of MB uncompressed.
        if (xmlPath != xmlOrGz) {
          final tmp = File(xmlPath);
          if (tmp.existsSync()) tmp.deleteSync();
        }
      }
      stampCatalogSource(dbPath, xmlOrGz, source: source);
    }

    return CatalogDatabase.open(dbPath);
  }

  /// Closes every cached catalog database, each once the lookups using it are
  /// done. Safe to call repeatedly; a later lookup opens the catalog again.
  Future<void> close() async {
    await Future.wait([
      for (final MapEntry(:key, value: catalog)
          in _openCatalogs.entries.toList())
        // Stays listed until closed, so that a lookup starting meanwhile waits
        // before it opens the same file.
        catalog.retire().then((_) {
          if (identical(_openCatalogs[key], catalog)) _openCatalogs.remove(key);
        }),
    ]);
  }

  // ── Cache directory ──────────────────────────────────────────────────────

  /// Per-user cache root, verified 0700 and owner-only. A shared world-writable
  /// temp dir would let another local user pre-create these predictably named
  /// files and feed the parser a database of their choosing — so every path
  /// that cannot be verified degrades to a private mkdtemp directory rather
  /// than to a predictable one.
  static final Directory _cacheDir = _createCacheDir();

  static Directory _createCacheDir() {
    final xdg = Platform.environment['XDG_CACHE_HOME'];
    final home = Platform.environment['HOME'];
    final base = (xdg != null && xdg.isNotEmpty)
        ? xdg
        : (home != null && home.isNotEmpty ? p.join(home, '.cache') : null);

    // With no per-user cache root to anchor to (daemons, systemd units,
    // minimal containers), a fixed name under the shared temp dir is exactly
    // the pre-creation target this cache must not offer. mkdtemp is 0700 and
    // unguessable by construction; the cost is one catalog rebuild per process.
    if (base != null) {
      try {
        final dir = Directory(p.join(base, 'flatpak_dart', 'appstream'));
        dir.createSync(recursive: true);
        if (_isPrivateDirectory(dir)) return dir;
      } catch (_) {
        // Unwritable, or something in the chain is not a directory.
      }
    }
    return Directory.systemTemp.createTempSync('flatpak_dart_appstream_');
  }

  /// Whether [dir] is a real directory — not a symlink someone else planted —
  /// that only its owner can read, write, or traverse.
  static bool _isPrivateDirectory(Directory dir) {
    if (Platform.isWindows) return true;
    if (FileSystemEntity.isLinkSync(dir.path)) return false;
    // createSync honours the umask, which may leave the directory group- or
    // world-readable, and a directory we inherited may be looser still. chmod
    // fails with EPERM when the directory belongs to another user, which is
    // the case that matters most here — so its exit code is the ownership
    // check, and the mode is read back rather than assumed.
    final ProcessResult chmod;
    try {
      chmod = Process.runSync('chmod', ['700', dir.path]);
    } on ProcessException {
      return false;
    }
    if (chmod.exitCode != 0) return false;
    final stat = dir.statSync();
    return stat.type == FileSystemEntityType.directory &&
        (stat.mode & 0x1FF) == 0x1C0; // 0700
  }

  String _dbPathFor(String key) => p.join(_cacheDir.path, '$key.sqlite');

  /// Ensure a plain XML file exists at [xmlDest], decompressing the source when
  /// it is gzip-compressed. Returns the path to the usable XML.
  Future<String> _materializeXml(String source, String xmlDest) async {
    if (!source.endsWith('.gz')) return source;
    // gzip.decode is synchronous and the catalog is tens of MB; decode off the
    // calling isolate so a UI thread is not blocked for the duration.
    await Isolate.run(() {
      final decoded = gzip.decode(File(source).readAsBytesSync());
      File(xmlDest).writeAsBytesSync(decoded, flush: true);
    });
    return xmlDest;
  }

  // ── Installed-app icons (pure Dart) ──────────────────────────────────────

  /// Absolute path to the best on-disk icon for the installed [app], or `null`.
  String? installedIconPathFor(FlatpakApplication app) =>
      resolveInstalledIconPath(app.installedPath, app.ref.name);

  /// Absolute path to the best on-disk icon for installed [appId], or `null`
  /// when it is not installed, ships no icon, or cannot be read.
  ///
  /// Resolves the one app's deploy directory directly rather than enumerating
  /// the installation to find it. For several apps use [installedIconPaths],
  /// which walks the installation once; prefer [installedIconPathFor] when the
  /// [FlatpakApplication] is already in hand.
  Future<String?> installedIconPath(String appId) async {
    final FlatpakApplication app;
    try {
      app = await _installation.getAppInfo(appId);
    } on FlatpakNotFoundException {
      return null;
    } on FlatpakServiceUnavailableException {
      return null;
    }
    return resolveInstalledIconPath(app.installedPath, appId);
  }

  /// Icon paths for [appIds], keyed by app id, from a single enumeration.
  /// Apps that are not installed or ship no icon are absent from the result.
  Future<Map<String, String>> installedIconPaths(
    Iterable<String> appIds,
  ) async {
    final wanted = appIds.toSet();
    if (wanted.isEmpty) return const {};

    final out = <String, String>{};
    for (final app in await _installation.listApplications()) {
      final id = app.ref.name;
      if (!wanted.contains(id) || out.containsKey(id)) continue;
      final icon = resolveInstalledIconPath(app.installedPath, id);
      if (icon != null) out[id] = icon;
    }
    return out;
  }
}

/// A catalog database and the number of lookups using it.
class _OpenCatalog {
  _OpenCatalog(this.source, this.database);

  /// The [catalogSourceStamp] of the file [database] was built from.
  final String? source;

  final Future<CatalogDatabase> database;

  int _users = 0;
  final _idle = Completer<void>();
  Future<void>? _retirement;

  bool get retired => _retirement != null;

  void acquire() => _users++;

  void release() {
    _users--;
    if (_users == 0 && retired) _idle.complete();
  }

  /// Closes [database] once no lookup uses it. Never throws. A retired catalog
  /// must not be acquired again.
  Future<void> retire() => _retirement ??= _close();

  Future<void> _close() async {
    if (_users > 0) await _idle.future;
    try {
      await (await database).close();
    } catch (_) {
      // It failed to open or close; either way nothing is left to wait for.
    }
  }
}
