import { useCallback, useEffect, useRef, useState } from "react";
import { ArrowDownLeft, ArrowLeftRight, ArrowUpRight, RefreshCw, Send, Wallet as WalletIcon } from "lucide-react";
import { useAuth } from "@/lib/AuthContext";
import { supabase } from "@/lib/supabaseClient";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import { Textarea } from "@/components/ui/textarea";
import { toast } from "sonner";

const money = (value, currency = "UGX") =>
  new Intl.NumberFormat("en-UG", { style: "currency", currency, maximumFractionDigits: 2 }).format(Number(value || 0));

const dateLabel = (value) =>
  value ? new Date(value).toLocaleString() : "—";

export default function CustomerWallet() {
  const { user } = useAuth();
  const [wallet, setWallet] = useState(null);
  const [wallets, setWallets] = useState([]);
  const [selectedWalletId, setSelectedWalletId] = useState(null);
  const [transfers, setTransfers] = useState([]);
  const [ledger, setLedger] = useState([]);
  const [loading, setLoading] = useState(true);
  const [refreshing, setRefreshing] = useState(false);
  const [sending, setSending] = useState(false);
  const [recipientEmail, setRecipientEmail] = useState("");
  const [amount, setAmount] = useState("");
  const [description, setDescription] = useState("");
  const [fundingRequests, setFundingRequests] = useState([]);
  const [requestType, setRequestType] = useState("top_up");
  const [requestRail, setRequestRail] = useState("mtn_momo");
  const [requestAmount, setRequestAmount] = useState("");
  const [destinationDetails, setDestinationDetails] = useState("");
  const [requesting, setRequesting] = useState(false);
  const pendingFundingRequest = useRef(null);
  const pendingTransfer = useRef(null);

  const loadWallet = useCallback(async (quiet = false) => {
    if (!user?.id) return;
    if (quiet) setRefreshing(true);
    else setLoading(true);

    try {
      const { data: walletRows, error: walletError } = await supabase
        .from("wallets")
        .select("id,user_id,balance,locked_balance,total_received,total_sent,currency,status,frozen_reason,created_at")
        .eq("user_id", user.id)
        .eq("provider_type", "user")
        .order("currency", { ascending: true });

      if (walletError) throw walletError;
      const availableWallets = walletRows || [];
      setWallets(availableWallets);
      const selectedWallet =
        availableWallets.find(item => item.id === selectedWalletId) ||
        availableWallets.find(item => item.currency === "USD") ||
        availableWallets[0] ||
        null;
      const walletData = selectedWallet;
      setWallet(walletData);
      if (walletData && walletData.id !== selectedWalletId) {
        setSelectedWalletId(walletData.id);
      }

      if (!walletData) {
        setTransfers([]);
        setLedger([]);
        setFundingRequests([]);
        return;
      }

      const [transferResult, ledgerResult, requestResult] = await Promise.all([
        supabase.from("wallet_transfers")
          .select("id,sender_user_id,recipient_user_id,amount,currency,status,description,created_at")
          .or(`sender_user_id.eq.${user.id},recipient_user_id.eq.${user.id}`)
          .eq("currency", walletData.currency)
          .order("created_at", { ascending: false })
          .limit(30),
        supabase.from("wallet_ledger_entries")
          .select("id,wallet_id,user_id,direction,amount,currency,transfer_id,description,created_at")
          .eq("wallet_id", walletData.id)
          .order("created_at", { ascending: false })
          .limit(30),
        supabase.from("wallet_funding_requests")
          .select("id,request_type,rail,amount,currency,status,review_note,created_at")
          .eq("user_id", user.id)
          .eq("currency", walletData.currency)
          .order("created_at", { ascending: false })
          .limit(20)
      ]);

      if (transferResult.error) throw transferResult.error;
      if (ledgerResult.error) throw ledgerResult.error;
      if (requestResult.error) throw requestResult.error;
      setTransfers(transferResult.data || []);
      setLedger(ledgerResult.data || []);
      setFundingRequests(requestResult.data || []);
    } catch (error) {
      console.error("Customer wallet load failed:", error);
      toast.error(error.message || "Unable to load your wallet.");
    } finally {
      setLoading(false);
      setRefreshing(false);
    }
  }, [user?.id, selectedWalletId]);

  useEffect(() => {
    loadWallet();
  }, [loadWallet]);

  async function sendMoney(event) {
    event.preventDefault();
    const numericAmount = Number(amount);

    if (!recipientEmail.trim() || !Number.isFinite(numericAmount) || numericAmount <= 0) {
      toast.error("Enter a valid recipient email and amount.");
      return;
    }
    if (!wallet || wallet.status !== "active") {
      toast.error("Your wallet is not active. Contact support.");
      return;
    }
    if (numericAmount > Math.max(0, Number(wallet.balance || 0) - Number(wallet.locked_balance || 0))) {
      toast.error("Insufficient available balance.");
      return;
    }

    const transferFingerprint = JSON.stringify([
      recipientEmail.trim().toLowerCase(),
      numericAmount,
      wallet.currency,
      description.trim() || null
    ]);
    if (pendingTransfer.current?.fingerprint !== transferFingerprint) {
      pendingTransfer.current = {
        fingerprint: transferFingerprint,
        idempotencyKey: crypto.randomUUID()
      };
    }

    setSending(true);
    try {
      const { error } = await supabase.rpc("transfer_wallet", {
        p_recipient_email: recipientEmail.trim().toLowerCase(),
        p_amount: numericAmount,
        p_currency: wallet.currency,
        p_idempotency_key: pendingTransfer.current.idempotencyKey,
        p_description: description.trim() || null
      });
      if (error) throw error;

      toast.success("Transfer submitted successfully.");
      setRecipientEmail("");
      setAmount("");
      setDescription("");
      pendingTransfer.current = null;
      await loadWallet(true);
    } catch (error) {
      console.error("Wallet transfer failed:", error);
      toast.error(error.message || "Transfer could not be completed.");
    } finally {
      setSending(false);
    }
  }

  async function submitFundingRequest(event) {
    event.preventDefault();
    const numericAmount = Number(requestAmount);
    if (!Number.isFinite(numericAmount) || numericAmount <= 0 || !destinationDetails.trim()) {
      toast.error("Enter a valid amount and payment details.");
      return;
    }
    if (!wallet || wallet.status !== "active") {
      toast.error("Your wallet is not active. Contact support.");
      return;
    }
    if (requestType === "withdrawal" && numericAmount > Math.max(0, Number(wallet.balance || 0) - Number(wallet.locked_balance || 0))) {
      toast.error("The withdrawal amount exceeds your available balance.");
      return;
    }

    const fingerprint = JSON.stringify([
      requestType, requestRail, numericAmount, destinationDetails.trim(), wallet.currency
    ]);
    if (pendingFundingRequest.current?.fingerprint !== fingerprint) {
      pendingFundingRequest.current = {
        fingerprint,
        idempotencyKey: crypto.randomUUID()
      };
    }

    setRequesting(true);
    try {
      const { data, error } = await supabase.rpc("create_wallet_funding_request", {
        p_request_type: requestType,
        p_rail: requestRail,
        p_amount: numericAmount,
        p_destination_details: destinationDetails.trim(),
        p_idempotency_key: pendingFundingRequest.current.idempotencyKey,
        p_wallet_type: "user",
        p_currency: wallet.currency
      });
      if (error) throw error;

      toast.success("Your request has been recorded for review. No money has moved.");
      setRequestAmount("");
      setDestinationDetails("");
      pendingFundingRequest.current = null;
      await loadWallet(true);
      return data;
    } catch (error) {
      console.error("Wallet funding request failed:", error);
      toast.error(error.message || "Your request could not be recorded.");
    } finally {
      setRequesting(false);
    }
  }

  if (loading) {
    return <div className="grid min-h-64 place-items-center"><div className="h-7 w-7 animate-spin rounded-full border-2 border-primary/30 border-t-primary" /></div>;
  }

  return (
    <div className="mx-auto max-w-6xl space-y-6">
      <div className="flex flex-wrap items-center justify-between gap-3">
        <div>
          <h1 className="text-2xl font-bold tracking-tight">My Wallet</h1>
          <p className="mt-1 text-sm text-muted-foreground">Your BlindPay balance and wallet activity.</p>
        </div>
        <Button variant="outline" size="sm" onClick={() => loadWallet(true)} disabled={refreshing}>
          <RefreshCw className={`mr-2 h-4 w-4 ${refreshing ? "animate-spin" : ""}`} /> Refresh
        </Button>
      </div>

      {!wallet ? (
        <div className="rounded-xl border border-border bg-card p-8 text-center">
          <WalletIcon className="mx-auto mb-3 h-9 w-9 text-muted-foreground" />
          <h2 className="font-semibold">Your wallet is being prepared</h2>
          <p className="mt-2 text-sm text-muted-foreground">A wallet has not yet been created for this account. Please contact BlindPay support if you need assistance.</p>
        </div>
      ) : (
        <>
          {wallets.length > 1 && (
            <div className="max-w-xs space-y-2">
              <Label htmlFor="customer-wallet-currency">Wallet currency</Label>
              <select
                id="customer-wallet-currency"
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
          <div className="grid gap-4 md:grid-cols-3">
            <div className="rounded-xl border border-primary/20 bg-gradient-to-br from-primary/15 to-card p-6">
              <p className="text-sm text-muted-foreground">Available balance</p>
              <p className="mt-2 break-all text-3xl font-bold">{money(Math.max(0, Number(wallet.balance || 0) - Number(wallet.locked_balance || 0)), wallet.currency)}</p>
              <p className="mt-2 text-xs text-muted-foreground">{wallet.currency} · {wallet.status}</p>
            </div>
            <div className="rounded-xl border border-border bg-card p-6">
              <p className="text-sm text-muted-foreground">Locked balance</p>
              <p className="mt-2 text-2xl font-semibold">{money(wallet.locked_balance, wallet.currency)}</p>
              <p className="mt-2 text-xs text-muted-foreground">Funds reserved for active transactions</p>
            </div>
            <div className="rounded-xl border border-border bg-card p-6">
              <p className="text-sm text-muted-foreground">Total received</p>
              <p className="mt-2 text-2xl font-semibold">{money(wallet.total_received, wallet.currency)}</p>
              <p className="mt-2 text-xs text-muted-foreground">Total sent: {money(wallet.total_sent, wallet.currency)}</p>
            </div>
          </div>

          {wallet.status !== "active" && (
            <div className="rounded-lg border border-amber-500/30 bg-amber-500/10 p-4 text-sm text-amber-200">
              Transfers are unavailable because this wallet is {wallet.status}. {wallet.frozen_reason || "Please contact support."}
            </div>
          )}

          <div className="grid gap-6 lg:grid-cols-[minmax(0,1fr)_minmax(0,1fr)]">
            <form onSubmit={submitFundingRequest} className="space-y-4 rounded-xl border border-border bg-card p-5">
              <div className="flex items-center gap-2">
                <ArrowDownLeft className="h-5 w-5 text-primary" />
                <h2 className="font-semibold">Top up or withdraw</h2>
              </div>
              <p className="text-sm text-muted-foreground">
                Submit a request using mobile money or bank. Requests are recorded for review only; this does not initiate a payment or move funds.
              </p>
              <div className="grid gap-3 sm:grid-cols-2">
                <div className="space-y-2">
                  <Label htmlFor="wallet-request-type">Request type</Label>
                  <select id="wallet-request-type" className="h-10 w-full rounded-md border border-input bg-background px-3 text-sm" value={requestType} onChange={e => setRequestType(e.target.value)}>
                    <option value="top_up">Top up wallet</option>
                    <option value="withdrawal">Withdraw funds</option>
                  </select>
                </div>
                <div className="space-y-2">
                  <Label htmlFor="wallet-request-rail">Payment method</Label>
                  <select id="wallet-request-rail" className="h-10 w-full rounded-md border border-input bg-background px-3 text-sm" value={requestRail} onChange={e => setRequestRail(e.target.value)}>
                    <option value="mtn_momo">MTN Mobile Money</option>
                    <option value="airtel_money">Airtel Money</option>
                    <option value="bank">Bank</option>
                  </select>
                </div>
              </div>
              <div className="space-y-2">
                <Label htmlFor="wallet-request-amount">Amount ({wallet.currency})</Label>
                <Input id="wallet-request-amount" type="number" min="0.01" step="0.01" required value={requestAmount} onChange={e => setRequestAmount(e.target.value)} placeholder="0.00" />
              </div>
              <div className="space-y-2">
                <Label htmlFor="wallet-request-destination">{requestType === "top_up" ? "Your payer phone number or bank reference" : "Your receiving phone number or bank account details"}</Label>
                <Input id="wallet-request-destination" required maxLength={200} value={destinationDetails} onChange={e => setDestinationDetails(e.target.value)} placeholder={requestRail === "bank" ? "Bank and account details" : "+256…"} />
              </div>
              <Button type="submit" className="w-full" disabled={requesting || wallet.status !== "active"}>
                {requesting ? "Submitting…" : requestType === "top_up" ? "Request wallet top-up" : "Request withdrawal"}
              </Button>
              <p className="text-xs text-muted-foreground">Provider processing remains disabled until BlindPay completes provider verification and reconciliation setup.</p>
            </form>

            <section className="space-y-3 rounded-xl border border-border bg-card p-5">
              <h2 className="font-semibold">Top-up and withdrawal requests</h2>
              {fundingRequests.length === 0 ? (
                <p className="py-8 text-center text-sm text-muted-foreground">No wallet funding requests yet.</p>
              ) : (
                <div className="divide-y divide-border">
                  {fundingRequests.map(item => (
                    <div key={item.id} className="flex items-start gap-3 py-3">
                      <div className="rounded-full bg-secondary p-2">
                        {item.request_type === "top_up" ? <ArrowDownLeft className="h-4 w-4" /> : <ArrowUpRight className="h-4 w-4" />}
                      </div>
                      <div className="min-w-0 flex-1">
                        <p className="text-sm font-medium">{item.request_type === "top_up" ? "Wallet top-up" : "Withdrawal"} · {item.status.replace(/_/g, " ")}</p>
                        <p className="text-xs text-muted-foreground">{item.rail.replace(/_/g, " ")} · {dateLabel(item.created_at)}</p>
                        {item.review_note && <p className="mt-1 text-xs text-muted-foreground">{item.review_note}</p>}
                      </div>
                      <p className="whitespace-nowrap text-sm font-semibold">{money(item.amount, item.currency)}</p>
                    </div>
                  ))}
                </div>
              )}
            </section>
          </div>

          <div className="grid gap-6 lg:grid-cols-[minmax(0,1fr)_minmax(0,1.2fr)]">
            <form onSubmit={sendMoney} className="space-y-4 rounded-xl border border-border bg-card p-5">
              <div className="flex items-center gap-2">
                <Send className="h-5 w-5 text-primary" />
                <h2 className="font-semibold">Send to a BlindPay user</h2>
              </div>
              <p className="text-sm text-muted-foreground">Send funds to another active BlindPay wallet using their registered email address.</p>
              <div className="space-y-2">
                <Label htmlFor="recipient-email">Recipient email</Label>
                <Input id="recipient-email" type="email" autoComplete="email" required value={recipientEmail} onChange={e => setRecipientEmail(e.target.value)} placeholder="recipient@example.com" />
              </div>
              <div className="space-y-2">
                <Label htmlFor="transfer-amount">Amount ({wallet.currency})</Label>
                <Input id="transfer-amount" type="number" min="0.01" step="0.01" required value={amount} onChange={e => setAmount(e.target.value)} placeholder="0.00" />
              </div>
              <div className="space-y-2">
                <Label htmlFor="transfer-description">Description (optional)</Label>
                <Textarea id="transfer-description" rows={2} maxLength={240} value={description} onChange={e => setDescription(e.target.value)} placeholder="What is this transfer for?" />
              </div>
              <Button type="submit" className="w-full" disabled={sending || wallet.status !== "active"}>
                {sending ? "Processing…" : "Send money"}
              </Button>
              <p className="text-xs text-muted-foreground">Transfers are processed by BlindPay's authenticated wallet service. This does not deposit or withdraw money through a mobile-money or bank provider.</p>
            </form>

            <section className="space-y-3 rounded-xl border border-border bg-card p-5">
              <div className="flex items-center gap-2">
                <ArrowLeftRight className="h-5 w-5 text-primary" />
                <h2 className="font-semibold">Recent transfers</h2>
              </div>
              {transfers.length === 0 ? <p className="py-8 text-center text-sm text-muted-foreground">No wallet transfers yet.</p> : (
                <div className="divide-y divide-border">
                  {transfers.map(item => {
                    const outgoing = item.sender_user_id === user.id;
                    return (
                      <div key={item.id} className="flex items-center gap-3 py-3">
                        <div className="rounded-full bg-secondary p-2">{outgoing ? <ArrowUpRight className="h-4 w-4" /> : <ArrowDownLeft className="h-4 w-4" />}</div>
                        <div className="min-w-0 flex-1">
                          <p className="text-sm font-medium">{outgoing ? "Sent" : "Received"} · {item.status}</p>
                          <p className="truncate text-xs text-muted-foreground">{item.description || "Wallet transfer"} · {dateLabel(item.created_at)}</p>
                        </div>
                        <p className="whitespace-nowrap text-sm font-semibold">{outgoing ? "−" : "+"}{money(item.amount, item.currency)}</p>
                      </div>
                    );
                  })}
                </div>
              )}
            </section>
          </div>

          <section className="rounded-xl border border-border bg-card p-5">
            <h2 className="font-semibold">Wallet statement</h2>
            <p className="mt-1 text-sm text-muted-foreground">Ledger entries recorded for this wallet.</p>
            {ledger.length === 0 ? <p className="py-8 text-center text-sm text-muted-foreground">No ledger activity yet.</p> : (
              <div className="mt-3 overflow-x-auto">
                <table className="w-full min-w-[620px] text-sm">
                  <thead><tr className="border-b border-border text-left text-xs uppercase text-muted-foreground"><th className="py-3 pr-4">Entry</th><th className="py-3 pr-4">Description</th><th className="py-3 pr-4">Date</th><th className="py-3 text-right">Amount</th></tr></thead>
                  <tbody>
                    {ledger.map(entry => (
                      <tr key={entry.id} className="border-b border-border/60">
                        <td className="py-3 pr-4">{entry.direction?.replace(/_/g, " ")}</td>
                        <td className="py-3 pr-4 text-muted-foreground">{entry.description || (entry.transfer_id ? `Transfer ${entry.transfer_id}` : "Wallet activity")}</td>
                        <td className="py-3 pr-4 text-muted-foreground">{dateLabel(entry.created_at)}</td>
                        <td className="py-3 text-right font-medium">{entry.direction === "debit" ? "−" : "+"}{money(entry.amount, entry.currency)}</td>
                      </tr>
                    ))}
                  </tbody>
                </table>
              </div>
            )}
          </section>
        </>
      )}
    </div>
  );
}
