import { useCallback, useEffect, useRef, useState } from "react";
import { Link } from "react-router-dom";
import { ChevronLeft, Bell, Shield, ArrowUpRight, RefreshCw, Wallet as WalletIcon } from "lucide-react";
import { useAuth } from "@/lib/AuthContext";
import { supabase } from "@/lib/supabaseClient";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import { toast } from "sonner";

const money = (value, currency = "USD") =>
  new Intl.NumberFormat("en-UG", {
    style: "currency",
    currency,
    maximumFractionDigits: 2,
  }).format(Number(value || 0));

const dateLabel = value => value ? new Date(value).toLocaleString() : "—";

export default function ProviderPortal() {
  const { user } = useAuth();
  const [wallet, setWallet] = useState(null);
  const [wallets, setWallets] = useState([]);
  const [selectedWalletId, setSelectedWalletId] = useState(null);
  const [requests, setRequests] = useState([]);
  const [activity, setActivity] = useState([]);
  const [loading, setLoading] = useState(true);
  const [refreshing, setRefreshing] = useState(false);
  const [view, setView] = useState("home");

  const load = useCallback(async (quiet = false) => {
    if (!user?.id) {
      setLoading(false);
      return;
    }

    if (quiet) setRefreshing(true);
    else setLoading(true);

    try {
      const { data: walletRows, error: walletError } = await supabase
        .from("wallets")
        .select("id,user_id,balance,locked_balance,total_received,total_sent,currency,status,frozen_reason,created_date")
        .eq("user_id", user.id)
        .eq("provider_type", "provider")
        .order("currency", { ascending: true });

      if (walletError) throw walletError;
      const availableWallets = walletRows || [];
      setWallets(availableWallets);
      const selectedWallet =
        availableWallets.find(item => item.id === selectedWalletId) ||
        availableWallets.find(item => item.currency === "UGX") ||
        availableWallets[0] ||
        null;
      const walletData = selectedWallet;
      setWallet(walletData);
      if (walletData && walletData.id !== selectedWalletId) {
        setSelectedWalletId(walletData.id);
      }

      if (!walletData) {
        setRequests([]);
        setActivity([]);
        return;
      }

      const [requestResult, activityResult] = await Promise.all([
        supabase
          .from("wallet_funding_requests")
          .select("id,request_type,rail,amount,currency,status,review_note,created_at")
          .eq("user_id", user.id)
          .eq("currency", walletData.currency)
          .order("created_at", { ascending: false })
          .limit(10),
        supabase
          .from("wallet_ledger_entries")
          .select("id,direction,amount,currency,description,created_at")
          .eq("wallet_id", walletData.id)
          .order("created_at", { ascending: false })
          .limit(10),
      ]);

      if (requestResult.error) throw requestResult.error;
      if (activityResult.error) throw activityResult.error;
      setRequests(requestResult.data || []);
      setActivity(activityResult.data || []);
    } catch (error) {
      console.error("Provider wallet load failed:", error);
      toast.error(error.message || "Unable to load your wallet.");
    } finally {
      setLoading(false);
      setRefreshing(false);
    }
  }, [user?.id, selectedWalletId]);

  useEffect(() => {
    load();
  }, [load]);

  if (loading) {
    return (
      <div className="flex items-center justify-center h-64">
        <div className="w-7 h-7 animate-spin rounded-full border-2 border-primary/30 border-t-primary" />
      </div>
    );
  }

  if (view === "withdraw") {
    return (
      <WithdrawScreen
        wallet={wallet}
        onBack={() => setView("home")}
        onDone={async () => {
          await load(true);
          setView("home");
        }}
      />
    );
  }

  return (
    <div className="max-w-xl mx-auto space-y-5">
      <div className="flex items-center justify-between py-2">
        <div className="flex items-center gap-2">
          <Shield className="w-5 h-5 text-primary" />
          <span className="font-bold">BlindPay</span>
        </div>
        <div className="flex items-center gap-3">
          <span className="text-xs text-muted-foreground">{user?.email}</span>
          <Bell className="w-4 h-4 text-muted-foreground" />
        </div>
      </div>

      {wallets.length > 1 && (
        <div className="space-y-2">
          <Label htmlFor="provider-wallet-currency">Wallet currency</Label>
          <select
            id="provider-wallet-currency"
            className="h-10 w-full rounded-md border border-input bg-background px-3 text-sm"
            value={wallet.id}
            onChange={event => setSelectedWalletId(event.target.value)}
          >
            {wallets.map(item => (
              <option key={item.id} value={item.id}>{item.currency}</option>
            ))}
          </select>
        </div>
      )}

      <div className="bg-gradient-to-br from-primary/20 to-transparent border border-primary/20 rounded-2xl p-6">
        <p className="text-sm text-muted-foreground">Welcome,</p>
        <h2 className="text-xl font-bold">Provider</h2>
        <p className="text-xs text-muted-foreground mt-3 mb-1">Available Credit</p>
        <p className="text-3xl font-extrabold font-mono">
          {money(Math.max(0, Number(wallet?.balance || 0) - Number(wallet?.locked_balance || 0)), wallet?.currency || "USD")}
        </p>
        <p className="mt-2 text-xs text-muted-foreground">
          {wallet ? `${wallet.currency} · ${wallet.status}` : "No wallet is linked to this account"}
        </p>
      </div>

      {!wallet && (
        <div className="rounded-xl border border-amber-500/30 bg-amber-500/10 p-4 text-sm">
          <div className="flex items-center gap-2 font-semibold">
            <WalletIcon className="h-4 w-4" /> Wallet not available
          </div>
          <p className="mt-1 text-muted-foreground">
            This account does not have a linked provider wallet yet. Withdrawal is unavailable until a wallet is linked.
          </p>
        </div>
      )}

      <Button
        onClick={() => setView("withdraw")}
        className="w-full h-12"
        disabled={!wallet || wallet.status !== "active"}
      >
        <ArrowUpRight className="mr-2 h-4 w-4" /> Withdraw Funds
      </Button>

      <Button asChild variant="outline" className="w-full h-12">
        <Link to="/my-wallet">Open My Wallet / Send Funds</Link>
      </Button>

      <div className="flex justify-end">
        <Button variant="ghost" size="sm" onClick={() => load(true)} disabled={refreshing}>
          <RefreshCw className={`mr-2 h-4 w-4 ${refreshing ? "animate-spin" : ""}`} />
          Refresh
        </Button>
      </div>

      <section className="bg-card border border-border rounded-2xl p-5">
        <p className="text-sm font-semibold mb-3">Recent Activity</p>
        {activity.length === 0 ? (
          <p className="py-5 text-center text-sm text-muted-foreground">No wallet activity yet.</p>
        ) : activity.map(item => (
          <div key={item.id} className="flex items-center justify-between gap-3 border-t border-border py-3 text-sm">
            <div className="min-w-0">
              <p className="font-medium capitalize">{item.direction}</p>
              <p className="truncate text-xs text-muted-foreground">{item.description || dateLabel(item.created_at)}</p>
            </div>
            <span className="whitespace-nowrap font-semibold">{money(item.amount, item.currency)}</span>
          </div>
        ))}
      </section>

      <section className="bg-card border border-border rounded-2xl p-5">
        <p className="text-sm font-semibold mb-3">Withdrawal Requests</p>
        {requests.filter(item => item.request_type === "withdrawal").length === 0 ? (
          <p className="py-5 text-center text-sm text-muted-foreground">No withdrawal requests yet.</p>
        ) : requests.filter(item => item.request_type === "withdrawal").map(item => (
          <div key={item.id} className="flex items-center justify-between gap-3 border-t border-border py-3 text-sm">
            <div>
              <p className="font-medium capitalize">{item.status.replace(/_/g, " ")}</p>
              <p className="text-xs text-muted-foreground">{item.rail.replace(/_/g, " ")} · {dateLabel(item.created_at)}</p>
            </div>
            <span className="whitespace-nowrap font-semibold">{money(item.amount, item.currency)}</span>
          </div>
        ))}
      </section>
    </div>
  );
}

function WithdrawScreen({ wallet, onBack, onDone }) {
  const [method, setMethod] = useState("mtn_momo");
  const [amount, setAmount] = useState("");
  const [destination, setDestination] = useState("");
  const [submitting, setSubmitting] = useState(false);
  const pendingRequest = useRef(null);

  async function withdraw(event) {
    event.preventDefault();

    const numericAmount = Number(amount);
    if (!wallet || wallet.status !== "active") {
      toast.error("Your wallet is not active. Contact support.");
      return;
    }
    if (!Number.isFinite(numericAmount) || numericAmount <= 0) {
      toast.error("Enter a valid withdrawal amount.");
      return;
    }
    if (numericAmount > Math.max(0, Number(wallet.balance || 0) - Number(wallet.locked_balance || 0))) {
      toast.error("The withdrawal amount exceeds your available balance.");
      return;
    }
    if (!destination.trim()) {
      toast.error("Enter the mobile-money number or bank account to receive funds.");
      return;
    }

    const fingerprint = JSON.stringify([wallet.id, method, numericAmount, destination.trim()]);
    if (pendingRequest.current?.fingerprint !== fingerprint) {
      pendingRequest.current = {
        fingerprint,
        idempotencyKey: crypto.randomUUID(),
      };
    }

    setSubmitting(true);
    try {
      const { error } = await supabase.rpc("create_wallet_funding_request", {
        p_request_type: "withdrawal",
        p_rail: method,
        p_amount: numericAmount,
        p_destination_details: destination.trim(),
        p_idempotency_key: pendingRequest.current.idempotencyKey,
        p_wallet_type: "provider",
        p_currency: wallet.currency,
      });
      if (error) throw error;

      pendingRequest.current = null;
      toast.success("Withdrawal request submitted for review. No money has been transferred.");
      await onDone();
    } catch (error) {
      console.error("Withdrawal request failed:", error);
      toast.error(error.message || "Your withdrawal request could not be submitted.");
    } finally {
      setSubmitting(false);
    }
  }

  return (
    <div className="mx-auto max-w-xl space-y-5">
      <div className="flex items-center gap-3">
        <Button type="button" variant="ghost" size="sm" onClick={onBack} aria-label="Go back to provider wallet">
          <ChevronLeft className="mr-1 h-5 w-5" /> Back
        </Button>
        <h1 className="text-xl font-bold">Withdraw Funds</h1>
      </div>

      <div className="rounded-xl border border-border bg-card p-5">
        <p className="text-sm text-muted-foreground">Available balance</p>
        <p className="mt-1 text-2xl font-bold">{money(Math.max(0, Number(wallet?.balance || 0) - Number(wallet?.locked_balance || 0)), wallet?.currency || "USD")}</p>
      </div>

      {!wallet || wallet.status !== "active" ? (
        <div className="rounded-xl border border-amber-500/30 bg-amber-500/10 p-4 text-sm">
          Your wallet is unavailable for withdrawals. Please contact support.
        </div>
      ) : Math.max(0, Number(wallet.balance || 0) - Number(wallet.locked_balance || 0)) <= 0 ? (
        <div className="rounded-xl border border-amber-500/30 bg-amber-500/10 p-4 text-sm">
          Your available balance is zero. Add funds before requesting a withdrawal.
        </div>
      ) : (
        <form onSubmit={withdraw} className="space-y-4 rounded-xl border border-border bg-card p-5">
          <div className="space-y-2">
            <Label htmlFor="provider-withdraw-method">Withdrawal method</Label>
            <select
              id="provider-withdraw-method"
              className="h-10 w-full rounded-md border border-input bg-background px-3 text-sm"
              value={method}
              onChange={event => setMethod(event.target.value)}
            >
              <option value="mtn_momo">MTN Mobile Money</option>
              <option value="airtel_money">Airtel Money</option>
              <option value="bank">Bank</option>
            </select>
          </div>
          <div className="space-y-2">
            <Label htmlFor="provider-withdraw-amount">Amount ({wallet.currency})</Label>
            <Input
              id="provider-withdraw-amount"
              type="number"
              min="0.01"
              max={Math.max(0, Number(wallet.balance || 0) - Number(wallet.locked_balance || 0))}
              step="0.01"
              required
              value={amount}
              onChange={event => setAmount(event.target.value)}
              placeholder="0.00"
            />
          </div>
          <div className="space-y-2">
            <Label htmlFor="provider-withdraw-destination">
              {method === "bank" ? "Receiving bank and account details" : "Receiving mobile-money number"}
            </Label>
            <Input
              id="provider-withdraw-destination"
              required
              maxLength={200}
              value={destination}
              onChange={event => setDestination(event.target.value)}
              placeholder={method === "bank" ? "Bank and account details" : "+256…"}
            />
          </div>
          <Button type="submit" className="w-full" disabled={submitting}>
            {submitting ? "Submitting request…" : "Submit withdrawal request"}
          </Button>
          <p className="text-xs text-muted-foreground">
            This records a request for administrator review only. It does not send money or debit your wallet. Provider payouts remain disabled until payment-provider verification is complete.
          </p>
        </form>
      )}
    </div>
  );
}
