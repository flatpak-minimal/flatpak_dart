// transaction_bridge.cpp — GObject signal handlers → PostCObject_DL.
//
// TransactionWorker — one per FlatpakInstallation, owns a single dedicated
// thread and a serial queue of pending transactions.

#include "transaction_bridge.h"

#include <cstring>

#include "flatpak_bridge.h"
#include "flatpak_post.h"
#include "open_installation.h"

// ── Post helpers ────────────────────────────────────────────────────────────

namespace {

template <typename T>
void post_glaze(Dart_Port port, uint8_t discriminator, const T& value) {
    auto payload = glz::write_binary(value);
    flatpak_nc::post_framed(port, discriminator, reinterpret_cast<const uint8_t*>(payload.data()),
                            payload.size());
}

void post_sentinel(Dart_Port port) {
    const uint8_t buf[1] = {0x01};
    flatpak_nc::post_copy(port, buf, 1);
}

void post_error(Dart_Port port, const char* msg) {
    flatpak_nc::post_framed_error(port, 0x02, msg);
}

const char* op_kind_str(FlatpakTransactionOperationType type) {
    switch (type) {
        case FLATPAK_TRANSACTION_OPERATION_INSTALL:
            return "install";
        case FLATPAK_TRANSACTION_OPERATION_UPDATE:
            return "update";
        case FLATPAK_TRANSACTION_OPERATION_INSTALL_BUNDLE:
            return "install";
        case FLATPAK_TRANSACTION_OPERATION_UNINSTALL:
            return "uninstall";
        default:
            return "unknown";
    }
}

const char* safe_str(const char* s) {
    return s ? s : "";
}

// libflatpak lists the operations in the order in which it runs them.
OverallShare share_of(FlatpakTransaction* tx, FlatpakTransactionOperation* op) {
    OverallShare share;
    GList* ops = flatpak_transaction_get_operations(tx);
    for (GList* l = ops; l != nullptr; l = l->next) {
        auto* other = static_cast<FlatpakTransactionOperation*>(l->data);
        if (flatpak_transaction_operation_get_is_skipped(other)) {
            continue;
        }
        const uint64_t weight =
            OverallShare::kBaseWeight + flatpak_transaction_operation_get_download_size(other);
        if (other == op) {
            share.before = share.total;
            share.weight = weight;
        }
        share.total += weight;
    }
    g_list_free_full(ops, g_object_unref);
    return share;
}

}  // anonymous namespace

// ── GObject signal handlers ─────────────────────────────────────────────────

static void on_new_operation(FlatpakTransaction* tx, FlatpakTransactionOperation* op,
                             FlatpakTransactionProgress* prog, gpointer port_ptr) {
    auto port = *static_cast<Dart_Port*>(port_ptr);
    auto ref = std::string(safe_str(flatpak_transaction_operation_get_ref(op)));
    auto kind = std::string(op_kind_str(flatpak_transaction_operation_get_operation_type(op)));

    const OverallShare share = share_of(tx, op);

    // Post an immediate "starting" event so Dart knows this op exists
    TransactionProgress start;
    start.op = kind;
    start.ref = ref;
    start.progress = 0;
    start.bytesTransferred = 0;
    start.bytesTotal = 0;
    start.status = "Starting";
    start.overall = share.percent(0);
    post_glaze(port, 0x10, start);

    auto* ctx = new ProgressCtx{
        .port = port,
        .ref = ref,
        .op_kind = kind,
        .share = share,
    };
    // g_signal_connect_data with notify frees ctx when the signal disconnects.
    g_signal_connect_data(
        prog, "changed", G_CALLBACK(+[](FlatpakTransactionProgress* prog, gpointer ctx_ptr) {
            auto* ctx = static_cast<ProgressCtx*>(ctx_ptr);

            TransactionProgress p;
            p.op = ctx->op_kind;
            p.ref = ctx->ref;
            p.progress = flatpak_transaction_progress_get_progress(prog);
            p.bytesTransferred = flatpak_transaction_progress_get_bytes_transferred(prog);
            p.bytesTotal = 0;  // no get_bytes_total API; use p.progress (0-100%) instead
            p.status = safe_str(flatpak_transaction_progress_get_status(prog));
            p.overall = ctx->share.percent(p.progress);

            post_glaze(ctx->port, 0x10, p);
        }),
        ctx, [](gpointer data, GClosure*) { delete static_cast<ProgressCtx*>(data); },
        static_cast<GConnectFlags>(0));
}

static void on_operation_done(FlatpakTransaction* tx, FlatpakTransactionOperation* op,
                              const char* /*commit*/, FlatpakTransactionResult /*result*/,
                              gpointer port_ptr) {
    auto port = *static_cast<Dart_Port*>(port_ptr);

    TransactionProgress done;
    done.op = op_kind_str(flatpak_transaction_operation_get_operation_type(op));
    done.ref = safe_str(flatpak_transaction_operation_get_ref(op));
    done.progress = 100;
    done.bytesTransferred = 0;
    done.bytesTotal = 0;
    done.status = "Done";
    done.overall = share_of(tx, op).percent(100);
    post_glaze(port, 0x10, done);
}

static gboolean on_ready(FlatpakTransaction*, gpointer /*self*/) {
    // Return TRUE to proceed with the transaction.
    // Without this handler, flatpak_transaction_run() never starts.
    return TRUE;
}

static gboolean on_choose_remote_for_ref(FlatpakTransaction*, const char* /*for_ref*/,
                                         const char* /*runtime_ref*/, const char* const* remotes,
                                         gpointer /*self*/) {
    // Auto-select the first available remote for runtime dependencies.
    return 0;  // index 0
}

// ── TransactionWorker ───────────────────────────────────────────────────────

TransactionWorker::TransactionWorker(FlatpakInstallation* inst)
    : inst_(static_cast<FlatpakInstallation*>(g_object_ref(inst))) {
    thread_ = std::thread(&TransactionWorker::loop, this);
}

TransactionWorker::~TransactionWorker() {
    {
        std::lock_guard lk(mu_);
        stop_ = true;
    }
    cv_.notify_one();
    thread_.join();
    g_object_unref(inst_);
}

void TransactionWorker::enqueue(PendingTx item) {
    {
        std::lock_guard lk(mu_);
        queue_.push(std::move(item));
    }
    cv_.notify_one();
}

void TransactionWorker::cancel_current() {
    std::lock_guard lk(mu_);
    if (current_cancel_) {
        g_cancellable_cancel(current_cancel_);
    }
}

void TransactionWorker::loop() {
    while (true) {
        PendingTx item;
        {
            std::unique_lock lk(mu_);
            cv_.wait(lk, [&] { return stop_ || !queue_.empty(); });
            if (stop_) {
                return;
            }
            item = std::move(queue_.front());
            queue_.pop();
            current_cancel_ = item.cancel;
        }
        if (item.continue_on_error) {
            execute_continuing(item);
        } else {
            execute(item);
        }
        {
            std::lock_guard lk(mu_);
            current_cancel_ = nullptr;
        }
        g_object_unref(item.cancel);
        g_clear_object(&item.tx);
    }
}

static void connect_progress(FlatpakTransaction* tx, const Dart_Port* port) {
    g_signal_connect(tx, "new-operation", G_CALLBACK(on_new_operation),
                     const_cast<Dart_Port*>(port));
    g_signal_connect(tx, "operation-done", G_CALLBACK(on_operation_done),
                     const_cast<Dart_Port*>(port));
    g_signal_connect(tx, "choose-remote-for-ref", G_CALLBACK(on_choose_remote_for_ref), nullptr);
}

void TransactionWorker::execute(const PendingTx& item) {
    g_signal_connect(item.tx, "ready", G_CALLBACK(on_ready), nullptr);
    connect_progress(item.tx, &item.port);

    g_autoptr(GError) err = nullptr;
    const bool ok = flatpak_transaction_run(item.tx, item.cancel, &err);

    ok ? post_sentinel(item.port) : post_error(item.port, err->message);
}

// ── Continuing after a failure ──────────────────────────────────────────────
//
// libflatpak has two ways to fail. Once the operations run, it asks through operation-error whether
// to go on. Before that, when it looks up the refs and their runtimes, one that cannot be found
// ends the transaction, and the error does not say which. Then each operation is looked up on its
// own, and the transaction runs again without those that fail.

namespace {

class Failures {
   public:
    explicit Failures(Dart_Port port) : port_(port) {
    }

    void add(const std::string& ref, const char* message) {
        if (count_++ == 0) {
            first_ = message;
        }
        post_glaze(port_, 0x12, TransactionFailure{.ref = ref, .message = message});
    }

    [[nodiscard]] int count() const {
        return count_;
    }

    [[nodiscard]] std::string summary() const {
        return count_ == 1 ? first_
                           : std::to_string(count_) + " refs failed, the first with: " + first_;
    }

   private:
    Dart_Port port_;
    int count_{0};
    std::string first_;
};

struct RunCtx {
    Failures* failures;
    GCancellable* cancel;
    bool look_up_only;
    bool ready;
};

gboolean on_ready_continuing(FlatpakTransaction*, gpointer data) {
    auto* ctx = static_cast<RunCtx*>(data);
    ctx->ready = true;
    return ctx->look_up_only ? FALSE : TRUE;
}

gboolean on_operation_error(FlatpakTransaction*, FlatpakTransactionOperation* op,
                            const GError* error, gint details, gpointer data) {
    auto* ctx = static_cast<RunCtx*>(data);
    if (g_cancellable_is_cancelled(ctx->cancel)) {
        return FALSE;
    }
    // Not fatal means an optional extension, such as a translation. The app works without it.
    if ((details & FLATPAK_TRANSACTION_ERROR_DETAILS_NON_FATAL) == 0) {
        ctx->failures->add(safe_str(flatpak_transaction_operation_get_ref(op)), error->message);
    }
    return TRUE;
}

bool add_op(FlatpakTransaction* tx, const TxOp& op, GError** err) {
    switch (op.kind) {
        case TxOp::Kind::Install:
            return flatpak_transaction_add_install(tx, op.remote.c_str(), op.target.c_str(),
                                                   nullptr, err);
        case TxOp::Kind::Update:
            return flatpak_transaction_add_update(tx, op.target.c_str(), nullptr, nullptr, err);
        case TxOp::Kind::Uninstall:
            return flatpak_transaction_add_uninstall(tx, op.target.c_str(), err);
        case TxOp::Kind::InstallBundle: {
            g_autoptr(GFile) file = g_file_new_for_path(op.target.c_str());
            return flatpak_transaction_add_install_bundle(tx, file, nullptr, err);
        }
    }
    return false;
}

// Runs the operations, or only looks them up. Moves those that could not be added to failures.
// On return ctx.ready tells whether libflatpak found everything it needs.
bool run_ops(FlatpakInstallation* inst, std::vector<TxOp>& ops, const Dart_Port* port, RunCtx& ctx,
             GError** err) {
    ctx.ready = false;
    g_autoptr(FlatpakTransaction) tx =
        flatpak_transaction_new_for_installation(inst, ctx.cancel, err);
    if (!tx) {
        return false;
    }
    std::vector<TxOp> added;
    for (auto& op : ops) {
        g_autoptr(GError) add_err = nullptr;
        if (add_op(tx, op, &add_err)) {
            added.push_back(std::move(op));
        } else {
            ctx.failures->add(op.target, add_err ? add_err->message : "could not be added");
        }
    }
    ops = std::move(added);
    if (ops.empty()) {
        ctx.ready = true;
        return true;
    }
    g_signal_connect(tx, "ready", G_CALLBACK(on_ready_continuing), &ctx);
    g_signal_connect(tx, "operation-error", G_CALLBACK(on_operation_error), &ctx);
    if (ctx.look_up_only) {
        g_signal_connect(tx, "choose-remote-for-ref", G_CALLBACK(on_choose_remote_for_ref),
                         nullptr);
    } else {
        connect_progress(tx, port);
    }
    return flatpak_transaction_run(tx, ctx.cancel, err);
}

}  // anonymous namespace

void TransactionWorker::execute_continuing(const PendingTx& item) {
    Failures failures(item.port);
    RunCtx ctx{.failures = &failures, .cancel = item.cancel, .look_up_only = false, .ready = false};
    std::vector<TxOp> ops = item.ops;

    g_autoptr(GError) err = nullptr;
    bool ok = run_ops(inst_, ops, &item.port, ctx, &err);

    if (!ok && !ctx.ready && !g_cancellable_is_cancelled(item.cancel)) {
        std::vector<TxOp> found;
        ctx.look_up_only = true;
        for (const auto& op : ops) {
            std::vector<TxOp> one{op};
            g_autoptr(GError) op_err = nullptr;
            if (run_ops(inst_, one, &item.port, ctx, &op_err) || ctx.ready) {
                found.push_back(op);
            } else if (g_cancellable_is_cancelled(item.cancel)) {
                break;
            } else {
                failures.add(op.target, op_err ? op_err->message : "could not be looked up");
            }
        }
        // If each is fine on its own, the first error stands.
        if (found.size() < ops.size()) {
            ctx.look_up_only = false;
            g_clear_error(&err);
            ok = found.empty() || run_ops(inst_, found, &item.port, ctx, &err);
        }
    }

    if (!ok) {
        post_error(item.port, err ? err->message : "the transaction failed");
    } else if (failures.count() > 0) {
        post_error(item.port, failures.summary().c_str());
    } else {
        post_sentinel(item.port);
    }
}

// ── C ABI — worker ──────────────────────────────────────────────────────────

extern "C" {

void* flatpak_worker_create(const char* installation) {
    auto* inst = open_installation(installation, nullptr);
    if (!inst) {
        return nullptr;
    }
    auto* w = new TransactionWorker(inst);
    g_object_unref(inst);
    return w;
}

void flatpak_worker_destroy(void* handle) {
    delete static_cast<TransactionWorker*>(handle);
}

void flatpak_worker_cancel_current(void* handle) {
    if (!handle) {
        return;
    }
    static_cast<TransactionWorker*>(handle)->cancel_current();
}

// ── C ABI — transaction handle ──────────────────────────────────────────────

// Returns null, with the error already posted to the port, when there is no transaction to run.
// The other functions here ignore a null handle, so the caller needs no check of its own.
void* flatpak_tx_create(void* worker_handle, Dart_Port port) {
    auto* worker = static_cast<TransactionWorker*>(worker_handle);
    if (!worker) {
        post_error(port, "could not open the installation");
        return nullptr;
    }

    g_autoptr(GError) err = nullptr;
    auto* tx = flatpak_transaction_new_for_installation(worker->installation(), nullptr, &err);
    if (!tx) {
        post_error(port, err ? err->message : "failed to create transaction");
        return nullptr;
    }

    auto* h = new TxHandle{
        .worker = worker,
        .tx = tx,
        .cancel = g_cancellable_new(),
        .port = port,
    };
    return h;
}

void flatpak_tx_continue_on_error(void* handle) {
    auto* h = static_cast<TxHandle*>(handle);
    if (!h) {
        return;
    }
    h->continue_on_error = true;
}

void flatpak_tx_destroy(void* handle) {
    auto* h = static_cast<TxHandle*>(handle);
    if (!h) {
        return;
    }
    if (h->tx) {
        g_object_unref(h->tx);
    }
    if (h->cancel) {
        g_object_unref(h->cancel);
    }
    delete h;
}

// Reports the failure and drops the transaction, so that submitting it does not run the operations
// that could be added. The caller has been told that it failed.
static void give_up(TxHandle* h, const char* message) {
    post_error(h->port, message);
    g_clear_object(&h->tx);
}

void flatpak_tx_add_install(void* handle, const char* remote, const char* ref) {
    auto* h = static_cast<TxHandle*>(handle);
    if (!h || !h->tx) {
        return;
    }
    if (h->continue_on_error) {
        h->ops.push_back({.kind = TxOp::Kind::Install, .remote = remote, .target = ref});
        return;
    }
    g_autoptr(GError) err = nullptr;
    if (!flatpak_transaction_add_install(h->tx, remote, ref, nullptr, &err)) {
        give_up(h, err ? err->message : "add_install failed");
    }
}

void flatpak_tx_add_update(void* handle, const char* ref) {
    auto* h = static_cast<TxHandle*>(handle);
    if (!h || !h->tx) {
        return;
    }
    if (h->continue_on_error) {
        h->ops.push_back({.kind = TxOp::Kind::Update, .remote = {}, .target = ref});
        return;
    }
    g_autoptr(GError) err = nullptr;
    if (!flatpak_transaction_add_update(h->tx, ref, nullptr, nullptr, &err)) {
        give_up(h, err ? err->message : "add_update failed");
    }
}

void flatpak_tx_add_uninstall(void* handle, const char* ref) {
    auto* h = static_cast<TxHandle*>(handle);
    if (!h || !h->tx) {
        return;
    }
    if (h->continue_on_error) {
        h->ops.push_back({.kind = TxOp::Kind::Uninstall, .remote = {}, .target = ref});
        return;
    }
    g_autoptr(GError) err = nullptr;
    if (!flatpak_transaction_add_uninstall(h->tx, ref, &err)) {
        give_up(h, err ? err->message : "add_uninstall failed");
    }
}

void flatpak_tx_add_install_bundle(void* handle, const char* bundle_path) {
    auto* h = static_cast<TxHandle*>(handle);
    if (!h || !h->tx) {
        return;
    }
    if (h->continue_on_error) {
        h->ops.push_back({.kind = TxOp::Kind::InstallBundle, .remote = {}, .target = bundle_path});
        return;
    }
    g_autoptr(GError) err = nullptr;
    g_autoptr(GFile) file = g_file_new_for_path(bundle_path);
    if (!flatpak_transaction_add_install_bundle(h->tx, file, nullptr, &err)) {
        give_up(h, err ? err->message : "add_install_bundle failed");
    }
}

void flatpak_tx_submit(void* handle) {
    auto* h = static_cast<TxHandle*>(handle);
    if (!h) {
        return;
    }
    if (!h->tx) {
        return;  // given up, and reported already
    }
    // Transfer ownership to the worker
    PendingTx ptx{
        .tx = h->tx,
        .cancel = h->cancel,
        .port = h->port,
        .continue_on_error = h->continue_on_error,
        .ops = std::move(h->ops),
    };
    h->tx = nullptr;  // worker owns it now
    h->cancel = nullptr;
    h->worker->enqueue(std::move(ptx));
}

}  // extern "C"
