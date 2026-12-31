import { CheckCircle, XCircle, Clock, ArrowRight } from "lucide-react";
import StatusBadge from "../StatusBadge";
import { formatCurrency, timeAgo } from "../../lib/helpers";

export default function OrderTimeline({ transactions, walletMap, orderId, onRefresh }) {
  return (
    <div className="bg-card border border-border rounded-xl p-5">
      <h3 className="text-sm font-semibold mb-4">Transaction Timeline</h3>

      {transactions.length === 0 ? (
        <p className="text-xs text-muted-foreground text-center py-8">
          No transactions yet
        </p>
      ) : (
        <div className="space-y-4">
          {transactions.map((tx, i) => (
            <div key={tx.id} className="flex gap-4">
              {/* Timeline */}
              <div className="flex flex-col items-center">
                <div
                  className={`w-8 h-8 rounded-full flex items-center justify-center ${
                    tx.status === "completed"
                      ? "bg-emerald-500/20 text-emerald-400"
                      : tx.status === "pending_approval"
                      ? "bg-yellow-500/20 text-yellow-400"
                      : tx.status === "rejected"
                      ? "bg-red-500/20 text-red-400"
                      : "bg-secondary text-muted-foreground"
                  }`}
                >
                  {tx.status === "completed" && <CheckCircle className="w-4 h-4" />}
                  {tx.status === "pending_approval" && <Clock className="w-4 h-4" />}
                  {tx.status === "rejected" && <XCircle className="w-4 h-4" />}
                  {!["completed", "pending_approval", "rejected"].includes(tx.status) && (
                    <ArrowRight className="w-4 h-4" />
                  )}
                </div>

                {i < transactions.length - 1 && (
                  <div className="w-px flex-1 bg-border mt-2" />
                )}
              </div>

              {/* Content */}
              <div className="flex-1 pb-4">
                <div className="flex items-center gap-2 flex-wrap">
                  <StatusBadge status={tx.type} />
                  <StatusBadge status={tx.status} />
                  <span className="text-xs font-mono text-muted-foreground">
                    {tx.tx_ref || tx.id?.slice(0, 8)}
                  </span>
                </div>

                <div className="mt-2 text-sm">
                  <span className="text-muted-foreground">
                    {tx.from_provider || "External"} →{" "}
                    {tx.to_provider || "External"}
                  </span>
                  <span className="ml-3 font-mono font-semibold">
                    {formatCurrency(tx.amount, tx.currency)}
                  </span>
                </div>

                <p className="text-[11px] text-muted-foreground mt-1">
                  {timeAgo(tx.created_date)}
                </p>


              </div>
            </div>
          ))}
        </div>
      )}
    </div>
  );
}