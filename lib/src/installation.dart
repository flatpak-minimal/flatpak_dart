// FlatpakInstallation — wraps the C++ InstallationReader handle.
// Reader is created once; each operation gets its own ReceivePort.

import 'dart:async';
import 'dart:ffi';
import 'dart:isolate';
import 'dart:typed_data';

import 'application.dart';
import 'exceptions.dart';
import 'ffi/bindings.dart';
import 'ffi/codec.dart';
import 'host_flatpak.dart';
import 'installation_info.dart';
import 'instance.dart';
import 'permissions.dart';
import 'remote.dart';

class FlatpakInstallation {
  final String name;
  late final Pointer<Void> _handle = FlatpakBindings.readerCreate(name);

  /// Set when this process is itself sandboxed, in which case launch/stop/list
  /// are delegated to the host `flatpak` CLI — libflatpak cannot do any of the
  /// three from inside a sandbox. Null on the host, where libflatpak is used
  /// directly. Injectable so the delegation is testable off a real sandbox.
  final HostFlatpak? _host;

  /// On the host, for the user and system installations: launches as a child
  /// `flatpak run`, so this process stays out of the app's systemd scope. See
  /// [HostFlatpak.child]. An installation at a path has no `flatpak run`
  /// option, and launches in-process.
  final HostFlatpak? _launcher;

  FlatpakInstallation(this.name, {HostFlatpak? host, HostFlatpak? launcher})
    : _host = host ?? (HostFlatpak.isSandboxed ? HostFlatpak() : null),
      _launcher =
          launcher ??
          (host == null &&
                  !HostFlatpak.isSandboxed &&
                  (name == 'user' || name == 'system')
              ? HostFlatpak.child(installation: name)
              : null);

  /// Builds an installation that always delegates to [host], regardless of
  /// whether this process is really sandboxed.
  FlatpakInstallation.delegatingTo(this.name, HostFlatpak host)
    : _host = host,
      _launcher = null;

  /// Invalidate libflatpak's cached data so subsequent reads return fresh results.
  void dropCaches() => FlatpakBindings.readerDropCaches(_handle);

  Future<List<FlatpakApplication>> listApplications({
    bool includeRuntimes = false,
  }) async {
    final port = ReceivePort('flatpak.listApps');
    final completer = Completer<List<FlatpakApplication>>();
    final results = <FlatpakApplication>[];

    port.listen((dynamic msg) {
      if (msg is! Uint8List) return;
      switch (msg[0]) {
        case 0x01:
          if (msg.length > 1) {
            results.add(GlazeCodec.decodeInstalledApp(msg, 1));
          }
        case 0x02:
          final err = GlazeCodec.decodeError(msg, 1);
          if (!completer.isCompleted) {
            completer.completeError(FlatpakNotFoundException(err));
          }
          port.close();
        case 0xFF:
          if (!completer.isCompleted) completer.complete(results);
          port.close();
      }
    });

    FlatpakBindings.readerListApps(
      _handle,
      port.sendPort.nativePort,
      includeRuntimes,
    );
    return completer.future;
  }

  Future<List<FlatpakRemote>> listRemotes() async {
    final port = ReceivePort('flatpak.listRemotes');
    final completer = Completer<List<FlatpakRemote>>();
    final results = <FlatpakRemote>[];

    port.listen((dynamic msg) {
      if (msg is! Uint8List) return;
      switch (msg[0]) {
        case 0x01:
          if (msg.length > 1) {
            results.add(GlazeCodec.decodeFlatpakRemote(msg, 1));
          }
        case 0x02:
          final err = GlazeCodec.decodeError(msg, 1);
          if (!completer.isCompleted) {
            completer.completeError(FlatpakRemoteException(err));
          }
          port.close();
        case 0xFF:
          if (!completer.isCompleted) completer.complete(results);
          port.close();
      }
    });

    FlatpakBindings.readerListRemotes(_handle, port.sendPort.nativePort);
    return completer.future;
  }

  Future<FlatpakRemote> getRemoteInfo(String remoteName) async {
    final port = ReceivePort('flatpak.remoteInfo');
    final completer = Completer<FlatpakRemote>();

    port.listen((dynamic msg) {
      if (msg is! Uint8List) return;
      switch (msg[0]) {
        case 0x01:
          if (msg.length > 1 && !completer.isCompleted) {
            completer.complete(GlazeCodec.decodeFlatpakRemote(msg, 1));
          }
        case 0x02:
          final err = GlazeCodec.decodeError(msg, 1);
          if (!completer.isCompleted) {
            completer.completeError(FlatpakNotFoundException(err));
          }
          port.close();
        case 0xFF:
          port.close();
      }
    });

    FlatpakBindings.readerGetRemoteInfo(
      _handle,
      port.sendPort.nativePort,
      remoteName,
    );
    return completer.future;
  }

  Stream<FlatpakRef> listRemoteApps(
    String remoteName, {
    String arch = '',
    bool includeRuntimes = false,
    bool waylandOnly = false,
  }) {
    final controller = StreamController<FlatpakRef>();
    final port = ReceivePort('flatpak.listRemoteApps');

    port.listen((dynamic msg) {
      if (msg is! Uint8List) return;
      switch (msg[0]) {
        case 0x01:
          if (msg.length > 1) {
            controller.add(GlazeCodec.decodeFlatpakRef(msg, 1));
          }
        case 0x02:
          final err = GlazeCodec.decodeError(msg, 1);
          controller.addError(FlatpakNotFoundException(err));
          controller.close();
          port.close();
        case 0xFF:
          controller.close();
          port.close();
      }
    });

    FlatpakBindings.readerListRemoteApps(
      _handle,
      port.sendPort.nativePort,
      remoteName,
      arch,
      includeRuntimes,
      waylandOnly: waylandOnly,
    );
    return controller.stream;
  }

  /// Details of the installed application [appId].
  ///
  /// Throws [FlatpakNotFoundException] if it is not installed, and
  /// [FlatpakServiceUnavailableException] if the installation could not be
  /// read, so that whether it is installed is not known.
  Future<FlatpakApplication> getAppInfo(
    String appId, {
    String arch = '',
    String branch = '',
  }) async {
    // Before the port: if this throws, an open port would keep the isolate
    // alive.
    final handle = _handle;
    final port = ReceivePort('flatpak.appInfo');
    final completer = Completer<FlatpakApplication>();

    port.listen((dynamic msg) {
      if (msg is! Uint8List) return;
      switch (msg[0]) {
        case 0x01:
          if (msg.length > 1 && !completer.isCompleted) {
            completer.complete(GlazeCodec.decodeInstalledApp(msg, 1));
          }
        case 0x02:
          final err = GlazeCodec.decodeError(msg, 1);
          if (!completer.isCompleted) {
            completer.completeError(FlatpakNotFoundException(err));
          }
          port.close();
        case 0x03:
          final err = GlazeCodec.decodeError(msg, 1);
          if (!completer.isCompleted) {
            completer.completeError(FlatpakServiceUnavailableException(err));
          }
          port.close();
        case 0xFF:
          port.close();
      }
    });

    FlatpakBindings.readerGetAppInfo(
      handle,
      port.sendPort.nativePort,
      appId,
      arch,
      branch,
    );
    return completer.future;
  }

  Future<List<FlatpakPermission>> getPermissions(String appId) async {
    final port = ReceivePort('flatpak.permissions');
    final completer = Completer<List<FlatpakPermission>>();
    final results = <FlatpakPermission>[];

    port.listen((dynamic msg) {
      if (msg is! Uint8List) return;
      switch (msg[0]) {
        case 0x01:
          results.add(GlazeCodec.decodeMetadataEntry(msg, 1));
        case 0x02:
          final err = GlazeCodec.decodeError(msg, 1);
          if (!completer.isCompleted) {
            completer.completeError(FlatpakNotFoundException(err));
          }
          port.close();
        case 0xFF:
          if (!completer.isCompleted) completer.complete(results);
          port.close();
      }
    });

    FlatpakBindings.readerGetPermissions(
      _handle,
      port.sendPort.nativePort,
      appId,
    );
    return completer.future;
  }

  Future<List<FlatpakRef>> checkForUpdates() async {
    final port = ReceivePort('flatpak.checkUpdates');
    final completer = Completer<List<FlatpakRef>>();
    final results = <FlatpakRef>[];

    port.listen((dynamic msg) {
      if (msg is! Uint8List) return;
      switch (msg[0]) {
        case 0x01:
          if (msg.length > 1) {
            results.add(GlazeCodec.decodeFlatpakRef(msg, 1));
          }
        case 0x02:
          final err = GlazeCodec.decodeError(msg, 1);
          if (!completer.isCompleted) {
            completer.completeError(FlatpakRemoteException(err));
          }
          port.close();
        case 0xFF:
          if (!completer.isCompleted) completer.complete(results);
          port.close();
      }
    });

    FlatpakBindings.readerCheckUpdates(_handle, port.sendPort.nativePort);
    return completer.future;
  }

  /// Fetch metadata (permissions) for a remote ref without installing it.
  Future<List<MetadataEntry>> fetchRemoteMetadata(
    String remote,
    String ref,
  ) async {
    final port = ReceivePort('flatpak.fetchMetadata');
    final completer = Completer<List<MetadataEntry>>();

    port.listen((dynamic msg) {
      if (msg is! Uint8List) return;
      switch (msg[0]) {
        case 0x01:
          if (msg.length > 1 && !completer.isCompleted) {
            completer.complete(GlazeCodec.decodeRemoteMetadata(msg, 1));
          }
        case 0x02:
          final err = GlazeCodec.decodeError(msg, 1);
          if (!completer.isCompleted) {
            completer.completeError(FlatpakNotFoundException(err));
          }
          port.close();
        case 0xFF:
          port.close();
      }
    });

    FlatpakBindings.readerFetchRemoteMetadata(
      _handle,
      port.sendPort.nativePort,
      remote,
      ref,
    );
    return completer.future;
  }

  /// Launch an installed application in its sandbox.
  /// Completes when the sandbox has been spawned (non-blocking on the app).
  /// Throws [FlatpakNotFoundException] if [appId] is not installed.
  ///
  /// For the user and system installations on the host, and from a sandbox,
  /// the launch runs `flatpak run` in another process (see [HostFlatpak]) and
  /// the instance comes from polling `flatpak ps`. If the app has not
  /// registered within the launch settle, the instance has an empty
  /// [FlatpakInstance.instanceId] and a [FlatpakInstance.childPid] of `0`.
  ///
  /// For an installation at a path, libflatpak launches in-process and returns
  /// the instance it created. Its [FlatpakInstance.childPid] is best effort:
  /// libflatpak reports `0` on a fresh instance, so the native side waits
  /// briefly for bwrap to write it, and it stays `0` if the app exits first or
  /// the wait times out.
  ///
  /// [activationToken] is a fresh `xdg_activation_v1` token for the app's
  /// first window. The in-process launch takes no environment, so it ignores
  /// the token.
  Future<FlatpakInstance> launch(
    String appId, {
    String arch = '',
    String branch = '',
    String commit = '',
    String activationToken = '',
  }) async {
    // libflatpak launches by exec'ing bwrap, which only exists on the host.
    // Inside a sandbox that fails with "failed to execute child process
    // bwrap", so delegate to the host through the Flatpak portal instead.
    // Needs --talk-name=org.freedesktop.Flatpak in the caller's finish-args.
    if (_host != null) {
      return _host.launch(
        appId,
        arch: arch,
        branch: branch,
        commit: commit,
        activationToken: activationToken,
      );
    }
    if (_launcher != null) {
      try {
        return await _launcher.launch(
          appId,
          arch: arch,
          branch: branch,
          commit: commit,
          activationToken: activationToken,
        );
      } on FlatpakLaunchException {
        // The child reports a missing app only by its exit status, with the
        // message in the log. Resolve the ref so that the caller still gets
        // FlatpakNotFoundException for it, as from the in-process launch.
        // When the installation cannot be read that is not known, and the
        // launch failure stands.
        try {
          await getAppInfo(appId, arch: arch, branch: branch);
        } on FlatpakServiceUnavailableException {
          // Fall through to the launch failure.
        }
        rethrow;
      }
    }

    final port = ReceivePort('flatpak.launch');
    final completer = Completer<FlatpakInstance>();
    FlatpakInstance? result;

    port.listen((dynamic msg) {
      if (msg is! Uint8List) return;
      switch (msg[0]) {
        case 0x01:
          if (msg.length > 1) {
            result = GlazeCodec.decodeInstance(msg, 1);
          }
        case 0x02:
          final err = GlazeCodec.decodeError(msg, 1);
          if (!completer.isCompleted) {
            completer.completeError(FlatpakNotFoundException(err));
          }
          port.close();
        case 0x03:
          final err = GlazeCodec.decodeError(msg, 1);
          if (!completer.isCompleted) {
            completer.completeError(FlatpakLaunchException(err));
          }
          port.close();
        case 0xFF:
          if (!completer.isCompleted) {
            final instance = result;
            if (instance != null) {
              completer.complete(instance);
            } else {
              completer.completeError(
                const FlatpakLaunchException('launch produced no instance'),
              );
            }
          }
          port.close();
      }
    });

    FlatpakBindings.readerLaunch(
      _handle,
      port.sendPort.nativePort,
      appId,
      arch,
      branch,
      commit,
    );
    return completer.future;
  }

  /// Terminate every running instance of [appId] across the host — flatpak
  /// instances are not scoped to an installation, so instances launched from
  /// the other installation are matched too.
  /// Returns as soon as SIGTERM has been sent to every matched instance;
  /// SIGKILL escalation continues in the background.
  ///
  /// Throws [FlatpakNotFoundException] if no running instance was found, and
  /// [FlatpakStopException] if instances were found but none could be
  /// signalled — the app is still running in that case.
  Future<void> stop(String appId) async {
    // flatpak_instance_get_all() reads $XDG_RUNTIME_DIR/.flatpak, which inside
    // a sandbox holds only this process's own instance.
    if (_host != null) return _host.stop(appId);

    final port = ReceivePort('flatpak.stop');
    final completer = Completer<void>();

    port.listen((dynamic msg) {
      if (msg is! Uint8List) return;
      switch (msg[0]) {
        case 0x02:
          final err = GlazeCodec.decodeError(msg, 1);
          if (!completer.isCompleted) {
            completer.completeError(FlatpakNotFoundException(err));
          }
          port.close();
        case 0x03:
          final err = GlazeCodec.decodeError(msg, 1);
          if (!completer.isCompleted) {
            completer.completeError(FlatpakStopException(err));
          }
          port.close();
        case 0xFF:
          if (!completer.isCompleted) completer.complete();
          port.close();
      }
    });

    FlatpakBindings.readerStop(_handle, port.sendPort.nativePort, appId);
    return completer.future;
  }

  /// List running sandbox instances across the host.
  ///
  /// The native side only ever posts 0x01 payloads and the 0xFF sentinel here;
  /// the 0x02 branch below is a defensive guard so an unexpected error frame
  /// completes the future instead of leaving the caller hanging.
  Future<List<FlatpakInstance>> listRunning() async {
    if (_host != null) return _host.listRunning();

    final port = ReceivePort('flatpak.listRunning');
    final completer = Completer<List<FlatpakInstance>>();
    final results = <FlatpakInstance>[];

    port.listen((dynamic msg) {
      if (msg is! Uint8List) return;
      switch (msg[0]) {
        case 0x01:
          if (msg.length > 1) {
            results.add(GlazeCodec.decodeInstance(msg, 1));
          }
        case 0x02:
          final err = GlazeCodec.decodeError(msg, 1);
          if (!completer.isCompleted) {
            completer.completeError(FlatpakNotFoundException(err));
          }
          port.close();
        case 0xFF:
          if (!completer.isCompleted) completer.complete(results);
          port.close();
      }
    });

    FlatpakBindings.readerListRunning(_handle, port.sendPort.nativePort);
    return completer.future;
  }

  /// Refresh the on-disk AppStream catalog for [remote] (empty [arch] = default).
  /// Wraps `flatpak_installation_update_appstream_sync`.
  Future<void> refreshAppstream(String remote, {String arch = ''}) async {
    final port = ReceivePort('flatpak.refreshAppstream');
    final completer = Completer<void>();

    port.listen((dynamic msg) {
      if (msg is! Uint8List) return;
      switch (msg[0]) {
        case 0x02:
          final err = GlazeCodec.decodeError(msg, 1);
          if (!completer.isCompleted) {
            completer.completeError(FlatpakRemoteException(err));
          }
          port.close();
        case 0xFF:
          if (!completer.isCompleted) completer.complete();
          port.close();
      }
    });

    FlatpakBindings.readerRefreshAppstream(
      _handle,
      port.sendPort.nativePort,
      remote,
      arch,
    );
    return completer.future;
  }

  Future<String> getVersion() => _readSingleString(
    FlatpakBindings.readerGetVersion,
    portName: 'flatpak.getVersion',
  );

  /// The host's default Flatpak architecture.
  Future<String> getDefaultArch() => _readSingleString(
    FlatpakBindings.readerGetDefaultArch,
    portName: 'flatpak.getDefaultArch',
  );

  /// Architectures Flatpak can run on this host, primary arch first.
  Future<List<String>> getSupportedArches() async {
    final port = ReceivePort('flatpak.getSupportedArches');
    final completer = Completer<List<String>>();
    final results = <String>[];

    port.listen((dynamic msg) {
      if (msg is! Uint8List) return;
      switch (msg[0]) {
        case 0x01:
          results.add(GlazeCodec.decodeError(msg, 1));
        case 0x02:
          final err = GlazeCodec.decodeError(msg, 1);
          if (!completer.isCompleted) {
            completer.completeError(FlatpakRemoteException(err));
          }
          port.close();
        case 0xFF:
          if (!completer.isCompleted) completer.complete(results);
          port.close();
      }
    });

    FlatpakBindings.readerGetSupportedArches(_handle, port.sendPort.nativePort);
    return completer.future;
  }

  /// Every configured Flatpak installation on this host (user + system installations).
  Future<List<FlatpakInstallationInfo>> listSystemInstallations() async {
    final port = ReceivePort('flatpak.listSystemInstallations');
    final completer = Completer<List<FlatpakInstallationInfo>>();
    final results = <FlatpakInstallationInfo>[];

    port.listen((dynamic msg) {
      if (msg is! Uint8List) return;
      switch (msg[0]) {
        case 0x01:
          if (msg.length > 1) {
            results.add(GlazeCodec.decodeInstallationInfo(msg, 1));
          }
        case 0x02:
          final err = GlazeCodec.decodeError(msg, 1);
          if (!completer.isCompleted) {
            completer.completeError(FlatpakRemoteException(err));
          }
          port.close();
        case 0xFF:
          if (!completer.isCompleted) completer.complete(results);
          port.close();
      }
    });

    FlatpakBindings.readerListSystemInstallations(
      _handle,
      port.sendPort.nativePort,
    );
    return completer.future;
  }

  Future<String> getRuntimeRef(
    String appId, {
    String arch = '',
    String branch = '',
  }) => _readSingleString(
    (handle, port) =>
        FlatpakBindings.readerGetRuntimeRef(handle, port, appId, arch, branch),
    portName: 'flatpak.getRuntimeRef',
  );

  /// Whether [ref] (e.g. `runtime/org.foo.Platform/x86_64/1.0`) is installed.
  Future<bool> isRefInstalled(String ref) async {
    final result = await _readSingleString(
      (handle, port) => FlatpakBindings.readerIsRefInstalled(handle, port, ref),
      portName: 'flatpak.isRefInstalled',
    );
    return result == '1';
  }

  /// Extension refs declared in [appId]'s metadata that are required
  /// (no `no-autodownload=true`) but not currently installed.
  Future<List<String>> listMissingExtensions(
    String appId, {
    String arch = '',
    String branch = '',
  }) async {
    final port = ReceivePort('flatpak.listMissingExtensions');
    final completer = Completer<List<String>>();
    final results = <String>[];

    port.listen((dynamic msg) {
      if (msg is! Uint8List) return;
      switch (msg[0]) {
        case 0x01:
          results.add(GlazeCodec.decodeError(msg, 1));
        case 0x02:
          final err = GlazeCodec.decodeError(msg, 1);
          if (!completer.isCompleted) {
            completer.completeError(FlatpakRemoteException(err));
          }
          port.close();
        case 0xFF:
          if (!completer.isCompleted) completer.complete(results);
          port.close();
      }
    });

    FlatpakBindings.readerListMissingExtensions(
      _handle,
      port.sendPort.nativePort,
      appId,
      arch,
      branch,
    );
    return completer.future;
  }

  Future<String> _readSingleString(
    void Function(Pointer<Void>, int) call, {
    required String portName,
  }) async {
    final port = ReceivePort(portName);
    final completer = Completer<String>();
    var result = '';

    port.listen((dynamic msg) {
      if (msg is! Uint8List) return;
      switch (msg[0]) {
        case 0x01:
          result = GlazeCodec.decodeError(msg, 1);
        case 0x02:
          final err = GlazeCodec.decodeError(msg, 1);
          if (!completer.isCompleted) {
            completer.completeError(FlatpakRemoteException(err));
          }
          port.close();
        case 0xFF:
          if (!completer.isCompleted) completer.complete(result);
          port.close();
      }
    });

    call(_handle, port.sendPort.nativePort);
    return completer.future;
  }

  void close() {
    final Pointer<Void> handle;
    try {
      handle = _handle;
    } on FlatpakServiceUnavailableException {
      return; // It could not be opened, so there is nothing to release.
    }
    FlatpakBindings.readerDestroy(handle);
  }
}
