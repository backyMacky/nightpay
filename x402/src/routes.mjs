import { masumiEscrowAddress } from "@x402/cardano";

export const MASUMI_ROUTE = "POST /start_job/escrow";

function networkById(config, id) {
  const network = config.networks.find((item) => item.id === id);
  if (!network) throw new Error(`network ${id} is not configured`);
  return network;
}

function defaultAccept(config, network, route) {
  return {
    scheme: "exact",
    network: network.id,
    payTo: network.payTo,
    price: {
      amount: route.amount,
      asset: route.asset || network.asset,
    },
    maxTimeoutSeconds: config.maxTimeoutSeconds,
    extra: {
      confirmationPolicy: { l1Confirmations: network.confirmations },
    },
  };
}

/**
 * Builds the x402 route table. Default routes offer every configured Cardano
 * network; the Masumi escrow route is deliberately single-network because the
 * scheme issues one seller-signed quote per digest.
 *
 * @param {object} config
 * @returns {Record<string, object>}
 */
export function buildRoutes(config) {
  const routes = {};
  for (const [pattern, route] of Object.entries(config.routes)) {
    const accepts = route.networks.map((id) => defaultAccept(config, networkById(config, id), route));
    routes[pattern] = {
      accepts,
      description: route.description || "NightPay paid API",
      mimeType: "application/json",
    };
  }

  if (config.masumi.enabled) {
    const network = networkById(config, config.masumi.network);
    let payTo;
    try {
      payTo = masumiEscrowAddress(network.id);
    } catch (error) {
      throw new Error(
        `cannot derive the Masumi escrow address for ${network.id}: ${error.message}`,
      );
    }
    routes[MASUMI_ROUTE] = {
      accepts: [
        {
          scheme: "exact",
          network: network.id,
          payTo,
          price: {
            amount: config.masumi.amount,
            asset: config.masumi.asset,
          },
          maxTimeoutSeconds: config.maxTimeoutSeconds,
          extra: {
            assetTransferMethod: "masumi",
            confirmationPolicy: { l1Confirmations: network.confirmations },
          },
        },
      ],
      description: "NightPay escrowed job (Masumi vested_pay)",
      mimeType: "application/json",
    };
  }

  return routes;
}

/** True when a path is the Masumi escrow route rewritten to /start_job upstream. */
export function isMasumiRoutePath(method, path) {
  return method === "POST" && path.replace(/\/+$/, "") === "/start_job/escrow";
}
