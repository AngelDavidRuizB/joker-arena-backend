import { describe, expect, it } from "vitest";
import { queueArguments } from "../src/messaging/consumer";

describe("queueArguments", () => {
  it("acota las colas: sin límite no hay cola (requisito del P4)", () => {
    const args = queueArguments({});
    expect(args["x-max-length"]).toBe(50_000);
    expect(args["x-max-length-bytes"]).toBe(64 * 1024 * 1024);
    expect(args["x-overflow"]).toBe("drop-head");
    expect(args["x-dead-letter-exchange"]).toBe("jokerarena.events.dlx");
    // Por defecto son colas clásicas: quorum solo cuando el clúster está activo.
    expect(args["x-queue-type"]).toBeUndefined();
  });

  it("permite colas quorum y sobrescribir los límites por entorno", () => {
    const args = queueArguments({
      QUEUE_TYPE: "quorum",
      QUEUE_MAX_LENGTH: "10",
      QUEUE_MAX_BYTES: "2048",
      QUEUE_OVERFLOW: "reject-publish",
      EVENTS_DLX: "custom.dlx",
    } as NodeJS.ProcessEnv);
    expect(args).toEqual({
      "x-max-length": 10,
      "x-max-length-bytes": 2048,
      "x-overflow": "reject-publish",
      "x-dead-letter-exchange": "custom.dlx",
      "x-queue-type": "quorum",
    });
  });

  it("ignora valores inválidos y usa el valor por defecto", () => {
    const args = queueArguments({ QUEUE_MAX_LENGTH: "-5", QUEUE_MAX_BYTES: "no-es-numero" } as NodeJS.ProcessEnv);
    expect(args["x-max-length"]).toBe(50_000);
    expect(args["x-max-length-bytes"]).toBe(64 * 1024 * 1024);
  });
});
