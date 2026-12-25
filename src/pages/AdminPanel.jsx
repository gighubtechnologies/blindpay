import { useState, useEffect, useCallback } from "react";
import { supabase } from "@/lib/supabaseClient";
import { Shield, AlertTriangle, Activity, Zap, Wallet, RefreshCw } from "lucide-react";
import MetricCard from "../components/MetricCard";
import StatusBadge from "../components/StatusBadge";
import { formatCurrency, timeAgo } from "../lib/helpers";

const FUNDING_SELECT = "id, wallet_id, user_id, request_type, rail, amount, currency, destination_details, status, reviewer_user_id, review_note, created_at, updated_at";

const NEXT_STATUSES = {
  pending: ["under_review", "rejected"],
  under_review: ["approved", "rejected"],
  approved: [],
  processing: [],
};

const STATUS_LABELS = {
  under_review: "Start review",
  approved: "Approve",
  processing: "Mark processing",
  completed: "Mark completed",
  rejected: "Reject",
};

export default function AdminPanel() {
  const [orders, setOrders] = useState([]);
  const [transactions, setTransactions] = useState([]);
  const [wallets, setWallets] = useState([]);
  const [disputes, setDisputes] = useState([]);
  const [logs, setLogs] = useState([]);
  const [fundingRequests, setFundingRequests] = useState([]);
  const [reviewNotes, setReviewNotes] = useState({});
  const [reviewingId, setReviewingId] = useState(null);
  const [fundingError, setFundingError] = useState("");
  const [fundingLoading, setFundingLoading] = useState(false);
  const [loading, setLoading] = useState(true);

  const loadFundingRequests = useCallback(async () => {
    setFundingLoading(true);
    setFundingError("");
    const { data, error } = await supabase
      .from("wallet_funding_requests")
      .select(FUNDING_SELECT)
      .order("created_at", { ascending: false })
      .limit(100);
    if (error) {
      setFundingError(error.message);
    } else {
      setFundingRequests(data || []);
    }
    setFundingLoading(false);
  }, []);

  const reviewFundingRequest = async (requestId, nextStatus) => {
    setReviewingId(requestId);
    setFundingError("");
    const { error } = await supabase.rpc("review_wallet_funding_request", {
      p_request_id: requestId,
      p_next_status: nextStatus,
      p_review_note: reviewNotes[requestId] || null,
    });
    if (error) {
      setFundingError(error.message);
    } else {
      setReviewNotes(current => ({ ...current, [requestId]: "" }));
      await loadFundingRequests();
    }
    setReviewingId(null);
  };

  useEffect(() => {
    async function load() {
      try {
        const [
          { data: o },
          { data: t },
          { data: w },
          { data: d },
          { data: l },
        ] = await Promise.all([
          supabase.from("orders").select("*").order("created_date", { ascending: false }).limit(100),
          supabase.from("transactions").select("*").order("created_date", { ascending: false }).limit(100),
          supabase.from("wallets").select("*"),
          supabase.from("disputes").select("*").order("created_date", { ascending: false }).limit(50),
          supabase.from("audit_logs").select("*").order("created_date", { ascending: false }).limit(20),
        ]);

        setOrders(o || []);
        setTransactions(t || []);
        setWallets(w || []);
        setDisputes(d || []);
        setLogs(l || []);
      } catch (err) {
        console.error("Error loading admin data:", err);
      } finally {
        setLoading(false);
      }
    }

    load();
    loadFundingRequests();
  }, [loadFundingRequests]);

  if (loading) {
    return (
      <div className="flex items-center justify-center h-64">
        <div className="w-6 h-6 border-2 border-primary/30 border-t-primary rounded-full animate-spin" />
      </div>
    );
  }

  const frozenOrders = orders.filter(o => o.frozen);
  const stuckOrders = orders.filter(o =>
    ["in_transit", "pending_final_approval"].includes(o.status) &&
    new Date() - new Date(o.updated_date) > 24 * 60 * 60 * 1000
  );

  const highRiskOrders = orders.filter(o => (o.risk_score || 0) > 60);
  const pendingApprovals = transactions.filter(t => t.status === "pending_approval");
  const frozenWallets = wallets.filter(w => w.status === "frozen");
  const pendingFundingRequests = fundingRequests.filter(r =>
    ["pending", "under_review", "approved", "processing"].includes(r.status)
  );

  const totalSystemFunds = wallets.reduce(
    (s, w) => s + (w.balance || 0) + (w.locked_balance || 0),
    0
  );

  return (
    <div className="space-y-6 animate-slide-in">
      <div className="flex items-center gap-3">
        <div className="w-10 h-10 rounded-xl bg-primary/15 flex items-center justify-center">
          <Shield className="w-5 h-5 text-primary" />
        </div>
        <div>
          <h1 className="text-2xl font-bold tracking-tight">Admin Control Center</h1>
          <p className="text-sm text-muted-foreground">
            Full system oversight and intervention tools
          </p>
        </div>
      </div>

      <div className="grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-4 gap-4">
        <MetricCard title="Total System Funds" value={formatCurrency(totalSystemFunds)} icon={Wallet} />
        <MetricCard title="Pending Approvals" value={pendingApprovals.length} icon={Activity} />
        <MetricCard title="Stuck Orders" value={stuckOrders.length} subtitle="No activity > 24h" icon={AlertTriangle} />
        <MetricCard title="High Risk Orders" value={highRiskOrders.length} icon={Zap} />
      </div>

      <div className="grid grid-cols-1 lg:grid-cols-2 gap-6">
        <div className="bg-card border border-border rounded-xl p-5">
          <h2 className="text-sm font-semibold mb-4 flex items-center gap-2">
            <AlertTriangle className="w-4 h-4 text-yellow-400" /> Active Alerts
          </h2>
          <div className="space-y-2">
            {frozenOrders.length > 0 && <AlertRow type="info" message={`${frozenOrders.length} frozen order(s)`} />}
            {frozenWallets.length > 0 && <AlertRow type="info" message={`${frozenWallets.length} frozen wallet(s)`} />}
            {stuckOrders.length > 0 && <AlertRow type="warning" message={`${stuckOrders.length} stuck order(s)`} />}
            {highRiskOrders.length > 0 && <AlertRow type="danger" message={`${highRiskOrders.length} high-risk order(s)`} />}
            {pendingApprovals.length > 0 && <AlertRow type="warning" message={`${pendingApprovals.length} pending approval(s)`} />}
            {disputes.filter(d => d.status === "open").length > 0 && (
              <AlertRow type="danger" message={`${disputes.filter(d => d.status === "open").length} open dispute(s)`} />
            )}
            {frozenOrders.length === 0 && stuckOrders.length === 0 && highRiskOrders.length === 0 &&
             pendingApprovals.length === 0 && disputes.filter(d => d.status === "open").length === 0 && (
              <p className="text-xs text-muted-foreground text-center py-4">No active alerts — system healthy</p>
            )}
          </div>
        </div>

        <div className="bg-card border border-border rounded-xl p-5">
          <h2 className="text-sm font-semibold mb-4">Recent Admin Actions</h2>
          <div className="space-y-2">
            {logs.filter(l => l.actor_role === "admin").slice(0, 8).map(l => (
              <div key={l.id} className="flex items-center gap-3 text-xs">
                <span className="text-muted-foreground w-16">{timeAgo(l.created_date)}</span>
                <span className="flex-1">{l.action?.replace(/_/g, " ")}</span>
                <span className="font-mono text-primary">{l.entity_id?.slice(0, 6)}</span>
              </div>
            ))}
            {logs.length === 0 && (
              <p className="text-xs text-muted-foreground text-center py-4">No recent actions</p>
            )}
          </div>
        </div>
      </div>

      <section className="bg-card border border-border rounded-xl p-5 space-y-4">
        <div className="flex flex-wrap items-center justify-between gap-3">
          <div>
            <h2 className="text-base font-semibold">Wallet funding & withdrawal requests</h2>
            <p className="text-xs text-muted-foreground">
              {pendingFundingRequests.length} active request(s) · Review actions do not move funds.
            </p>
          </div>
          <button
            type="button"
            onClick={loadFundingRequests}
            disabled={fundingLoading}
            className="inline-flex items-center gap-2 rounded-lg border border-border px-3 py-2 text-xs hover:bg-secondary disabled:opacity-50"
          >
            <RefreshCw className={`h-3.5 w-3.5 ${fundingLoading ? "animate-spin" : ""}`} />
            Refresh
          </button>
        </div>

        {fundingError && (
          <div role="alert" className="rounded-lg border border-red-500/30 bg-red-500/10 p-3 text-xs text-red-400">
            {fundingError}
          </div>
        )}

        {fundingLoading && fundingRequests.length === 0 ? (
          <p className="py-6 text-center text-xs text-muted-foreground">Loading wallet requests…</p>
        ) : fundingRequests.length === 0 ? (
          <p className="py-6 text-center text-xs text-muted-foreground">No wallet funding or withdrawal requests yet.</p>
        ) : (
          <div className="space-y-3">
            {fundingRequests.map(request => {
              const nextStatuses = NEXT_STATUSES[request.status] || [];
              return (
                <article key={request.id} className="rounded-lg border border-border p-4 space-y-3">
                  <div className="flex flex-wrap items-start justify-between gap-3">
                    <div className="space-y-1">
                      <div className="flex flex-wrap items-center gap-2">
                        <span className="text-sm font-semibold capitalize">{request.request_type.replace("_", " ")}</span>
                        <StatusBadge status={request.status} />
                      </div>
                      <p className="text-xs text-muted-foreground">
                        {request.rail.replace("_", " ").toUpperCase()} · {timeAgo(request.created_at)}
                      </p>
                    </div>
                    <span className="text-base font-semibold tabular-nums">
                      {formatCurrency(request.amount, request.currency)}
                    </span>
                  </div>

                  <div className="rounded-md bg-secondary/40 p-3">
                    <p className="text-[11px] text-muted-foreground mb-1">Payer / destination details</p>
                    <p className="text-xs break-words">{request.destination_details}</p>
                  </div>

                  {request.review_note && (
                    <p className="text-xs text-muted-foreground">Previous review note: {request.review_note}</p>
                  )}

                  {nextStatuses.length > 0 && (
                    <div className="space-y-2">
                      <textarea
                        value={reviewNotes[request.id] || ""}
                        onChange={event => setReviewNotes(current => ({ ...current, [request.id]: event.target.value }))}
                        maxLength={500}
                        rows={2}
                        placeholder="Optional review note (max 500 characters)"
                        className="w-full rounded-lg border border-border bg-background px-3 py-2 text-xs outline-none focus:ring-1 focus:ring-primary"
                      />
                      <div className="flex flex-wrap gap-2">
                        {nextStatuses.map(nextStatus => (
                          <button
                            key={nextStatus}
                            type="button"
                            disabled={reviewingId === request.id}
                            onClick={() => reviewFundingRequest(request.id, nextStatus)}
                            className={`rounded-lg px-3 py-2 text-xs font-medium disabled:opacity-50 ${
                              nextStatus === "rejected"
                                ? "border border-red-500/30 text-red-400 hover:bg-red-500/10"
                                : "bg-primary text-primary-foreground hover:opacity-90"
                            }`}
                          >
                            {reviewingId === request.id ? "Saving…" : STATUS_LABELS[nextStatus]}
                          </button>
                        ))}
                      </div>
                    </div>
                  )}
                </article>
              );
            })}
          </div>
        )}
      </section>

      {pendingApprovals.length > 0 && (
        <div className="bg-card border border-yellow-500/20 rounded-xl p-5">
          <h2 className="text-sm font-semibold mb-4 flex items-center gap-2">
            <Activity className="w-4 h-4 text-yellow-400" /> Pending Approvals
          </h2>
          <div className="space-y-2">
            {pendingApprovals.map(tx => (
              <div key={tx.id} className="flex items-center gap-4 p-3 rounded-lg bg-secondary/30">
                <StatusBadge status={tx.type} />
                <span className="text-xs font-mono text-primary">{tx.tx_ref || tx.id?.slice(0, 8)}</span>
                <span className="text-xs text-muted-foreground">{tx.from_provider || "External"} → {tx.to_provider || "External"}</span>
                <span className="text-xs font-mono font-semibold ml-auto">{formatCurrency(tx.amount, tx.currency)}</span>
              </div>
            ))}
          </div>
        </div>
      )}
    </div>
  );
}

function AlertRow({ type, message }) {
  const colors = {
    info: "bg-blue-500/10 border-blue-500/20 text-blue-400",
    warning: "bg-yellow-500/10 border-yellow-500/20 text-yellow-400",
    danger: "bg-red-500/10 border-red-500/20 text-red-400",
  };

  return <div className={`px-3 py-2 rounded-lg border text-xs font-medium ${colors[type]}`}>{message}</div>;
}
