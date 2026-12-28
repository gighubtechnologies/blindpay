export default function TransactionActions({ tx }) {
  if (tx.status === "pending_approval") {
    return (
      <span
        className="text-xs text-amber-400"
        title="Secure server-side transaction approval is not yet deployed."
      >
        Awaiting secure review
      </span>
    );
  }

  return <span className="text-xs text-muted-foreground">—</span>;
}
