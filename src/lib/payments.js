// Eversend payment integration.
// Disabled until the Platform API contract is confirmed.

export const PAYMENT_PROVIDER = "eversend";
export const PAYMENT_ENABLED = false;

export const PAYMENT_DISABLED_MESSAGE =
  "Eversend payments are not enabled yet. Please try again later.";

export async function requestPayment() {
  throw new Error(PAYMENT_DISABLED_MESSAGE);
}

export async function syncPayments() {
  throw new Error(PAYMENT_DISABLED_MESSAGE);
}
