import { toMasumiSellerSigner } from "@x402/cardano";
import { ExactCardanoScheme } from "@x402/cardano/exact/server";

/**
 * Builds the Cardano server scheme for one network. Only the Masumi network
 * gets a quote issuer; the other networks keep plain `default` transfers.
 *
 * @param {object} config
 * @param {{id: string}} network
 * @param {import("./masumi-store.mjs").FileMasumiTermsStorage | null} storage
 * @returns {import("@x402/core/types").SchemeNetworkServer}
 */
export function createCardanoScheme(config, network, storage) {
  const options = {};
  if (config.masumi.enabled && config.masumi.network === network.id) {
    if (!storage) throw new Error("Masumi is enabled but no terms storage was provided");
    const seller = toMasumiSellerSigner({
      mnemonic: config.masumi.mnemonic,
      network: network.id,
    });
    options.masumiStorage = storage;
    options.masumi = {
      seller,
      agentIdentifier: config.masumi.agentIdentifier,
      sellerReturnAddress: config.masumi.sellerReturnAddress,
    };
    if (config.masumi.commitment === "body") {
      options.masumi.commitment = ({ transportContext }) => {
        const httpContext = transportContext?.request || transportContext;
        const adapter = httpContext?.adapter || transportContext?.adapter || httpContext;
        const body = adapter?.getBody?.();
        return [
          {
            name: "body",
            canonicalization: "jcs",
            mediaType: "application/json",
            content: body ?? {},
            // The buyer already has the bytes; echoing them would bloat the 402.
            echoContent: false,
          },
        ];
      };
    }
  }
  return new ExactCardanoScheme(options);
}
