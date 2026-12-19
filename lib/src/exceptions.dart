/// Base class for all flatpak_dart exceptions.
sealed class FlatpakException implements Exception {
  final String message;
  const FlatpakException(this.message);
  @override
  String toString() => '$runtimeType: $message';
}

/// The operation failed due to insufficient polkit authorization.
final class FlatpakPermissionException extends FlatpakException {
  const FlatpakPermissionException(super.message);
}

/// A flatpak installation could not be opened or read, or the polkit agent
/// rejected the authorization request.
final class FlatpakServiceUnavailableException extends FlatpakException {
  const FlatpakServiceUnavailableException(super.message);
}

/// An in-progress transaction failed.
final class FlatpakTransactionException extends FlatpakException {
  final String ref;

  /// What failed, when the transaction went on after a failure. Everything
  /// else in it was done. Empty for a transaction that stops at the first
  /// failure, which is the default.
  final List<FlatpakTransactionFailure> failures;

  /// True when another process currently holds the OSTree repo lock.
  /// Typically means GNOME Software, the flatpak CLI, or another
  /// flatpak_dart client is already running a transaction.
  bool get isAlreadyRunning =>
      message.contains('already running') ||
      message.contains('FLATPAK_ERROR_ALREADY_RUNNING');

  /// True when the caller cancelled via FlatpakTransaction.cancel().
  bool get isCancelled => message.contains('Operation was cancelled');

  const FlatpakTransactionException(
    super.message, {
    required this.ref,
    this.failures = const [],
  });
}

/// One app or runtime that a transaction could not install, update or remove.
class FlatpakTransactionFailure {
  /// The full ref. It can be one that the caller did not ask for, such as the
  /// runtime of an app.
  final String ref;
  final String message;

  const FlatpakTransactionFailure({required this.ref, required this.message});

  @override
  String toString() => '$ref: $message';
}

/// The requested application or runtime was not found.
final class FlatpakNotFoundException extends FlatpakException {
  const FlatpakNotFoundException(super.message);
}

/// A remote management operation failed.
final class FlatpakRemoteException extends FlatpakException {
  const FlatpakRemoteException(super.message);
}

/// Launching an application failed.
final class FlatpakLaunchException extends FlatpakException {
  const FlatpakLaunchException(super.message);
}

/// Stopping an application failed. Distinct from [FlatpakNotFoundException]:
/// running instances *were* matched, but none of them could be signalled.
final class FlatpakStopException extends FlatpakException {
  const FlatpakStopException(super.message);
}
