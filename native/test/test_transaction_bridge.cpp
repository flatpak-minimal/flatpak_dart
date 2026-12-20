// test_transaction_bridge.cpp — Tests for transaction types and glaze
// roundtrip. TransactionWorker lifecycle tests require exported symbols
// and are covered by integration tests instead.

#include <gtest/gtest.h>

#include <vector>

#include "flatpak_types.h"
#include "transaction_bridge.h"

// ── PendingTx struct ────────────────────────────────────────────────────────

TEST(PendingTx, CanBeDefaultConstructed) {
    PendingTx ptx{};
    EXPECT_EQ(ptx.tx, nullptr);
    EXPECT_EQ(ptx.cancel, nullptr);
    EXPECT_EQ(ptx.port, 0);
}

// ── ProgressCtx struct ──────────────────────────────────────────────────────

TEST(ProgressCtx, CapturesRefAndOpKind) {
    ProgressCtx ctx{
        .port = 42,
        .ref = "app/org.gnome.Calculator/x86_64/stable",
        .op_kind = "install",
    };
    EXPECT_EQ(ctx.port, 42);
    EXPECT_EQ(ctx.ref, "app/org.gnome.Calculator/x86_64/stable");
    EXPECT_EQ(ctx.op_kind, "install");
}

TEST(ProgressCtx, EmptyRefIsValid) {
    ProgressCtx ctx{
        .port = 0,
        .ref = "",
        .op_kind = "update",
    };
    EXPECT_TRUE(ctx.ref.empty());
    EXPECT_EQ(ctx.op_kind, "update");
}

// ── TxHandle struct ─────────────────────────────────────────────────────────

TEST(TxHandle, CanBeConstructedWithNulls) {
    TxHandle h{
        .worker = nullptr,
        .tx = nullptr,
        .cancel = nullptr,
        .port = 0,
    };
    EXPECT_EQ(h.worker, nullptr);
    EXPECT_EQ(h.tx, nullptr);
}

// ── TransactionProgress glaze roundtrip ─────────────────────────────────────

TEST(TransactionProgress, GlazeRoundtrip) {
    TransactionProgress orig;
    orig.op = "install";
    orig.ref = "app/org.gnome.Calculator/x86_64/stable";
    orig.progress = 75;
    orig.bytesTransferred = 50 * 1024 * 1024;
    orig.bytesTotal = 71 * 1024 * 1024;
    orig.status = "Downloading";

    auto buf = glz::write_binary(orig);

    TransactionProgress decoded;
    glz::read_binary(buf, decoded);

    EXPECT_EQ(decoded.op, "install");
    EXPECT_EQ(decoded.ref, orig.ref);
    EXPECT_EQ(decoded.progress, 75u);
    EXPECT_EQ(decoded.bytesTransferred, orig.bytesTransferred);
    EXPECT_EQ(decoded.status, "Downloading");
}

TEST(TransactionProgress, ZeroBytesTotalPhase) {
    TransactionProgress p;
    p.op = "install";
    p.ref = "app/org.gnome.Calculator/x86_64/stable";
    p.progress = 0;
    p.bytesTransferred = 10 * 1024 * 1024;
    p.bytesTotal = 0;
    p.status = "Downloading";

    auto buf = glz::write_binary(p);

    TransactionProgress decoded;
    glz::read_binary(buf, decoded);

    EXPECT_EQ(decoded.bytesTotal, 0u);
    EXPECT_EQ(decoded.bytesTransferred, p.bytesTransferred);
}

// ── Overall progress ────────────────────────────────────────────────────────

TEST(OverallShare, RunsFromZeroToHundredAcrossOperations) {
    // A runtime of 75 and an app of 25.
    const OverallShare runtime{.before = 0, .weight = 75, .total = 100};
    const OverallShare app{.before = 75, .weight = 25, .total = 100};

    EXPECT_EQ(runtime.percent(0), 0u);
    EXPECT_EQ(runtime.percent(50), 37u);
    EXPECT_EQ(runtime.percent(100), 75u);
    EXPECT_EQ(app.percent(0), 75u);
    EXPECT_EQ(app.percent(100), 100u);
}

TEST(OverallShare, StaysWithinHundred) {
    const OverallShare only{.before = 0, .weight = 10, .total = 10};
    EXPECT_EQ(only.percent(250), 100u);
    EXPECT_EQ(OverallShare{}.percent(50), 0u);
}

TEST(TransactionProgress, OverallRoundtrip) {
    TransactionProgress orig;
    orig.progress = 100;
    orig.status = "Done";
    orig.overall = 42;

    TransactionProgress decoded;
    glz::read_binary(glz::write_binary(orig), decoded);

    EXPECT_EQ(decoded.progress, 100u);
    EXPECT_EQ(decoded.overall, 42u);
}

// The same bytes are in test/codec_golden_test.dart, for the Dart side.
TEST(TransactionProgress, GoldenBytes) {
    TransactionProgress p;
    p.op = "install";
    p.ref = "app/a/b/c";
    p.progress = 75;
    p.bytesTransferred = 1024;
    p.bytesTotal = 2048;
    p.status = "Done";
    p.overall = 42;

    const std::string expected(
        "\x07\0\0\0\0\0\0\0install"
        "\x09\0\0\0\0\0\0\0app/a/b/c"
        "\x4b\0\0\0"
        "\0\x04\0\0\0\0\0\0"
        "\0\x08\0\0\0\0\0\0"
        "\x04\0\0\0\0\0\0\0Done"
        "\x2a\0\0\0",
        68);
    const auto buf = glz::write_binary(p);
    EXPECT_EQ(std::string(buf.begin(), buf.end()), expected);
}
