import { Smartphone } from "lucide-react";

export default function MobileMoneyPayment() {
  return (
    <div className="rounded-lg border border-border p-3 space-y-3 w-full max-w-md">
      <div className="flex items-center gap-2 text-sm font-medium">
        <Smartphone className="w-4 h-4" />
        Mobile money deposit
      </div>

      <div className="rounded-md bg-muted/40 p-3 space-y-1">
        <p className="text-sm font-medium">
          Eversend integration is being configured
        </p>
        <p className="text-xs text-muted-foreground">
          Mobile money collections will become available after the
          Platform API configuration and payment verification are completed.
          No payment request has been sent.
        </p>
      </div>
    </div>
  );
}
