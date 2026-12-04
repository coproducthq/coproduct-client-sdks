import type { CoproductClientLike } from './generated/coproduct_ffi_uniffi';

// The native client of the shared Coproduct instance. Kept in this module,
// which imports only a type, so the paywall and onboarding subpaths can reach
// the analytics calls without importing the base entrypoint and its native
// module installation.
let sharedClient: CoproductClientLike | undefined;

/**
 * Sets, or clears with undefined, the native client of the shared Coproduct
 * instance. Internal: called by initialize and shutdown.
 */
export function setSharedNativeClient(
  client: CoproductClientLike | undefined
): void {
  sharedClient = client;
}

/**
 * The shared Coproduct instance's native client, or undefined when the SDK is
 * not initialized.
 */
export function sharedNativeClient(): CoproductClientLike | undefined {
  return sharedClient;
}
