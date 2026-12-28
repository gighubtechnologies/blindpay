import { useState, useEffect } from "react";
import { supabase } from "@/lib/supabaseClient";
import { useAuth } from "@/lib/AuthContext";
import { Bell, Shield } from "lucide-react";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { formatCurrency } from "../lib/helpers";
import { toast } from "sonner";

const VIEWS = { HOME: "home", SPEND: "spend", WITHDRAW: "withdraw" };

export default function ProviderPortal() {
  const { user } = useAuth();
  const [wallets, setWallets] = useState([]);
  const [transactions, setTransactions] = useState([]);
  const [loading, setLoading] = useState(true);
  const [view, setView] = useState(VIEWS.HOME);
  const [selectedWallet, setSelectedWallet] = useState(null);

  async function load(providerUserId = user?.id) {
    if (!providerUserId) {
      setWallets([]);
      setTransactions([]);
      setSelectedWallet(null);
      setLoading(false);
      return;
    }

    setLoading(true);

    try {
      const [walletResult, transactionResult] = await Promise.all([
        supabase
          .from("wallets")
          .select("*")
          .eq("user_id", providerUserId)
          .eq("provider_type", "provider")
          .order("created_date", { ascending: false }),
        supabase
          .from("transactions")
          .select("*")
          .eq("user_id", providerUserId)
          .order("created_date", { ascending: false })
          .limit(20),
      ]);

      if (walletResult.error) throw walletResult.error;
      if (transactionResult.error) throw transactionResult.error;

      const ownWallets = walletResult.data || [];
      setWallets(ownWallets);
      setTransactions(transactionResult.data || []);

      setSelectedWallet((current) =>
        ownWallets.find((wallet) => wallet.id === current?.id) ||
        ownWallets[0] ||
        null
      );
    } catch (error) {
      console.error("Provider portal load failed:", error);
      toast.error("Failed to load your wallet information.");
      setWallets([]);
      setTransactions([]);
      setSelectedWallet(null);
    } finally {
      setLoading(false);
    }
  }

  useEffect(() => {
    load(user?.id);
  }, [user?.id]);

  if (loading) {
    return (
      <div className="flex items-center justify-center h-64">
        <div className="w-6 h-6 border-2 border-primary/30 border-t-primary rounded-full animate-spin" />
      </div>
    );
  }

  if (view === VIEWS.SPEND) {
    return (
      <SpendCreditScreen
        wallet={selectedWallet}
        providers={wallets.filter(w => w.id !== selectedWallet?.id)}
        onBack={() => setView(VIEWS.HOME)}
        onDone={() => { load(); setView(VIEWS.HOME); }}
      />
    );
  }

  if (view === VIEWS.WITHDRAW) {
    return (
      <WithdrawScreen
        wallet={selectedWallet}
        onBack={() => setView(VIEWS.HOME)}
        onDone={() => { load(); setView(VIEWS.HOME); }}
      />
    );
  }

  // The query is already scoped to the authenticated user's transaction rows.
  const myTxs = transactions;

  return (
    <div className="max-w-md mx-auto space-y-4">
      <div className="flex items-center justify-between py-2">
        <div className="flex items-center gap-2">
          <Shield className="w-5 h-5 text-primary" />
          <span className="font-bold">BlindPay</span>
        </div>
        <Bell className="w-4 h-4 text-muted-foreground" />
      </div>

      <div className="bg-gradient-to-br from-primary/20 to-transparent border border-primary/20 rounded-2xl p-6">
        <p className="text-sm text-muted-foreground">Welcome,</p>
        <h2 className="text-xl font-bold">{selectedWallet?.provider_name || "Provider"}</h2>
        <p className="text-xs text-muted-foreground mt-3 mb-1">Available Credit</p>
        <p className="text-3xl font-extrabold font-mono">
          {formatCurrency(selectedWallet?.balance || 0, selectedWallet?.currency)}
        </p>
      </div>

      <Button onClick={() => setView(VIEWS.SPEND)} className="w-full h-14 text-lg font-extrabold bg-accent">
        Spend Credit
      </Button>

      <Button onClick={() => setView(VIEWS.WITHDRAW)} variant="outline" className="w-full h-12">
        Withdraw Funds
      </Button>

      <div className="bg-card border border-border rounded-2xl p-5">
        <p className="text-sm font-semibold mb-4">Recent Activity</p>
        {myTxs.slice(0, 6).map(tx => (
          <div key={tx.id} className="flex justify-between text-sm gap-3">
            <span className="capitalize">
              {String(tx.type || "Transaction").replaceAll("_", " ")}
              <span className="text-xs text-muted-foreground ml-2">
                {tx.status || ""}
              </span>
            </span>
            <span>{formatCurrency(tx.amount, selectedWallet?.currency)}</span>
          </div>
        ))}
        {myTxs.length === 0 && (
          <p className="text-sm text-muted-foreground">No recent activity.</p>
        )}
      </div>
    </div>
  );
}

/* ========================= */
/* SPEND CREDIT */
/* ========================= */


function SpendCreditScreen({ onBack }) {
  return (
    <div className="space-y-4">
      <button onClick={onBack}>Back</button>
      <div className="rounded-xl border border-border p-4 space-y-2">
        <h2 className="font-semibold">Provider-to-provider transfers</h2>
        <p className="text-sm text-muted-foreground">
          Transfers are temporarily unavailable while the secure server-side workflow is being completed.
          No wallet balance has been changed.
        </p>
      </div>
      <Button variant="outline" onClick={onBack}>Return to wallet</Button>
    </div>
  );
}

function WithdrawScreen({ wallet, onBack, onDone }) {
  const [method, setMethod] = useState("mtn_momo");
  const [amount, setAmount] = useState("");
  const [destination, setDestination] = useState("");
  const [submitting, setSubmitting] = useState(false);

  async function withdraw() {
    const requestedAmount = Number(amount);

    if (!wallet?.id) {
      toast.error("Wallet not found. Please reload and try again.");
      return;
    }
    if (!Number.isFinite(requestedAmount) || requestedAmount <= 0 ||
        !/^\d+(\.\d{1,2})?$/.test(amount.trim())) {
      toast.error("Enter a valid amount with no more than two decimal places.");
      return;
    }
    if (!destination.trim() || destination.trim().length < 3) {
      toast.error("Enter your mobile money number or bank account details.");
      return;
    }

    setSubmitting(true);
    try {
      const { data: userResult, error: userError } = await supabase.auth.getUser();
      if (userError || !userResult?.user) {
        throw new Error("Your session has expired. Please sign in again.");
      }

      const { error } = await supabase.rpc("create_wallet_funding_request", {
        p_request_type: "withdrawal",
        p_rail: method,
        p_amount: requestedAmount,
        p_destination_details: destination.trim(),
        p_idempotency_key: crypto.randomUUID(),
      });

      if (error) throw error;

      toast.success("Withdrawal request submitted for review. This is not yet a completed payout.");
      onDone();
    } catch (error) {
      toast.error(error.message || "Unable to submit withdrawal request.");
    } finally {
      setSubmitting(false);
    }
  }

  return (
    <div className="space-y-4">
      <button onClick={onBack}>Back</button>
      <h2 className="text-lg font-bold">Withdraw funds</h2>
      <p className="text-sm text-muted-foreground">
        Available balance: {formatCurrency(wallet?.balance || 0, wallet?.currency)}
      </p>

      <div className="space-y-2">
        <label htmlFor="withdraw-amount" className="text-sm font-medium">
          Amount ({wallet?.currency || "UGX"})
        </label>
        <Input
          id="withdraw-amount"
          type="number"
          min="0.01"
          step="0.01"
          max={wallet?.balance || undefined}
          value={amount}
          onChange={e => setAmount(e.target.value)}
          placeholder="Enter amount"
        />
      </div>

      <div className="space-y-2">
        <label htmlFor="withdraw-method" className="text-sm font-medium">Payout method</label>
        <select
          id="withdraw-method"
          className="w-full rounded-md border border-input bg-background px-3 py-2 text-sm"
          value={method}
          onChange={e => setMethod(e.target.value)}
        >
          <option value="mtn_momo">MTN Mobile Money</option>
          <option value="airtel_money">Airtel Money</option>
          <option value="bank">Bank transfer</option>
        </select>
      </div>

      <div className="space-y-2">
        <label htmlFor="withdraw-destination" className="text-sm font-medium">
          Destination details
        </label>
        <Input
          id="withdraw-destination"
          value={destination}
          onChange={e => setDestination(e.target.value)}
          placeholder={method === "bank" ? "Account name, bank and account number" : "Mobile money number"}
        />
      </div>

      <Button className="w-full" onClick={withdraw} disabled={submitting}>
        {submitting ? "Submitting…" : "Submit withdrawal request"}
      </Button>
    </div>
  );
}
