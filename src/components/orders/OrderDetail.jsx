import { useState, useEffect } from "react";
import { supabase } from "@/lib/supabaseClient";
import { ArrowLeft } from "lucide-react";
import RiskAssessment from "./RiskAssessment";
import { Button } from "@/components/ui/button";
import StatusBadge from "../StatusBadge";
import { formatCurrency } from "../../lib/helpers";
import { toast } from "sonner";
import OrderTimeline from "./OrderTimeline";
import FeeBreakdown from "../FeeBreakdown";
import MobileMoneyPayment from "./MobileMoneyPayment";

export default function OrderDetail({ order, onBack, onRefresh }) {
  const [transactions, setTransactions] = useState([]);
  const [wallets, setWallets] = useState([]);
  const [auditLogs, setAuditLogs] = useState([]);
  const [allOrders, setAllOrders] = useState([]);
  const [loading, setLoading] = useState(true);

  useEffect(() => {
    async function load() {
      setLoading(true);

      const [txRes, walletRes, logRes, orderRes] = await Promise.all([
        supabase.from("transactions").select("*").eq("order_id", order.id).order("created_date", { ascending: false }),
        supabase.from("wallets").select("*"),
        supabase.from("audit_logs").select("*").eq("entity_id", order.id).order("created_date", { ascending: false }),
        supabase.from("orders").select("*").order("created_date", { ascending: false }).limit(100),
      ]);

      if (txRes.error || walletRes.error || logRes.error || orderRes.error) {
        toast.error("Failed to load order data");
        setLoading(false);
        return;
      }

      setTransactions(txRes.data || []);
      setWallets(walletRes.data || []);
      setAuditLogs(logRes.data || []);
      setAllOrders(orderRes.data || []);
      setLoading(false);
    }

    load();
  }, [order.id]);

  const walletMap = {};
  wallets.forEach(w => { walletMap[w.id] = w; });

  return (
    <div className="space-y-6 animate-slide-in">
      <div className="flex items-center gap-3">
        <Button variant="ghost" size="icon" onClick={onBack}>
          <ArrowLeft className="w-4 h-4" />
        </Button>

        <div className="flex-1">
          <div className="flex items-center gap-3">
            <h1 className="text-xl font-bold font-mono">
              {order.order_ref || order.id?.slice(0, 12)}
            </h1>
            <StatusBadge status={order.status} />
            {order.frozen && (
              <span className="text-xs bg-blue-500/15 text-blue-400 px-2 py-0.5 rounded">
                FROZEN
              </span>
            )}
          </div>

          <p className="text-sm text-muted-foreground">
            {order.customer_name} · {formatCurrency(order.total_amount, order.currency)}
          </p>
        </div>
      </div>

      <div className="flex flex-wrap gap-2">
        {order.status === "pending_deposit" && (
          <MobileMoneyPayment order={order} onRefresh={onRefresh} />
        )}

        {["in_escrow", "in_transit"].includes(order.status) && (
          <FeeBreakdown amount={order.total_amount} currency={order.currency} />
        )}
      </div>

      <OrderTimeline
        transactions={transactions}
        walletMap={walletMap}
        orderId={order.id}
        onRefresh={onRefresh}
      />

      <RiskAssessment
        order={order}
        transactions={transactions}
        auditLogs={auditLogs}
        allOrders={allOrders}
        onRefresh={onRefresh}
      />
    </div>
  );
}