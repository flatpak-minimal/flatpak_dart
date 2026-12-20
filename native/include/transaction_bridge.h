// TransactionBridge — GObject signal bridge for FlatpakTransaction.
//
// Owns one FlatpakTransaction; runs it synchronously on the worker thread.
// All GObject signals are forwarded as kExternalTypedData to dart_port.
//
// Discriminator byte at offset 0:
//   0x10 = TransactionProgress (in-flight)
//   0x01 = success sentinel
//   0x02 = error (glaze-encoded string)
//   0x12 = one ref failed, the transaction goes on (TransactionFailure)
#pragma once
#include <flatpak/flatpak.h>

#include <algorithm>
#include <condition_variable>
#include <mutex>
#include <queue>
#include <string>
#include <thread>
#include <vector>

#include "dart_api_dl.h"
#include "flatpak_types.h"

// ── TxOp — an operation a caller asked for ───────────────────────────────

struct TxOp {
    enum class Kind { Install, Update, Uninstall, InstallBundle };
    Kind kind;
    std::string remote;  // Install only
    std::string target;  // the ref, or the path of a bundle
};

// ── PendingTx — one per batch of operations ──────────────────────────────

struct PendingTx {
    FlatpakTransaction* tx;  // transfer-full
    GCancellable* cancel;
    Dart_Port port;  // single port: 0x10=progress, 0x01=done, 0x02=err

    // Run the rest when one fails. The worker then builds its own transactions from ops, and tx is
    // null.
    bool continue_on_error{false};
    std::vector<TxOp> ops;
};

// ── OverallShare — the part of a transaction that one operation makes up ─
//
// Operations run one after the other, each with its own 0-100. Weighting them
// by download size gives one percentage for the transaction.

struct OverallShare {
    uint64_t before{};  // weight of the operations ahead of this one
    uint64_t weight{};  // weight of this one
    uint64_t total{};   // weight of all

    // Added to each download size, so that an operation with nothing to download, such as an
    // uninstall, counts too.
    static constexpr uint64_t kBaseWeight = uint64_t{1024} * 1024;

    [[nodiscard]] uint32_t percent(uint32_t progress) const {
        if (total == 0) {
            return 0;
        }
        const double done = static_cast<double>(before) +
                            static_cast<double>(weight) * std::min(progress, 100U) / 100.0;
        return static_cast<uint32_t>(std::min(100.0, done * 100.0 / static_cast<double>(total)));
    }
};

// ── ProgressCtx — per-operation context for the progress signal ──────────
//
// Captures the ref string at on_new_operation time so the progress handler
// can include it in each TransactionProgress payload. Freed via
// GClosureNotify when the signal disconnects.

struct ProgressCtx {
    Dart_Port port;
    std::string ref;      // captured from FlatpakTransactionOperation
    std::string op_kind;  // "install" | "update" | "uninstall"
    OverallShare share;
};

// ── TransactionWorker — serial queue, one per FlatpakInstallation ────────
//
// Why serial? flatpak_transaction_run() acquires an exclusive OSTree repo
// lock for the installation directory. Two concurrent calls on the same
// installation either deadlock or fail with FLATPAK_ERROR_ALREADY_RUNNING.
// The serial queue ensures each transaction runs to completion before
// the next begins.
//
// Cross-installation parallelism (user vs system) is fine: they have
// separate OSTree repos and separate TransactionWorkers.

class TransactionWorker {
   public:
    explicit TransactionWorker(FlatpakInstallation* inst);
    ~TransactionWorker();

    // Enqueue a transaction; returns immediately.
    // Ownership of tx and cancel transfers to the worker.
    void enqueue(PendingTx item);

    // Signal the currently-executing transaction to cancel.
    void cancel_current();

    // Access the installation (needed to create FlatpakTransaction objects).
    [[nodiscard]] FlatpakInstallation* installation() const {
        return inst_;
    }

   private:
    void loop();
    void execute(const PendingTx& item);
    void execute_continuing(const PendingTx& item);

    FlatpakInstallation* inst_;
    std::thread thread_;
    std::mutex mu_;
    std::condition_variable cv_;
    std::queue<PendingTx> queue_;
    GCancellable* current_cancel_{nullptr};
    bool stop_{false};
};

// ── TxHandle — accumulates operations before submit ──────────────────────

struct TxHandle {
    TransactionWorker* worker;
    FlatpakTransaction* tx;
    GCancellable* cancel;
    Dart_Port port;
    bool continue_on_error{false};
    std::vector<TxOp> ops;
};
