import Redis from "ioredis";

/** Dirección de un Sentinel (patrón de replicación del P4). */
export interface SentinelAddress {
  host: string;
  port: number;
}

/**
 * `REDIS_SENTINELS="host:port,host:port"` → direcciones de Sentinel.
 * Con Sentinel el cliente descubre al primario vigente y se reconecta al nuevo tras un
 * failover, sin reiniciar el servicio ni cambiar `REDIS_URL`.
 */
export function parseSentinels(raw: string | undefined): SentinelAddress[] {
  return (raw ?? "")
    .split(",")
    .map((entry) => entry.trim())
    .filter(Boolean)
    .map((entry) => {
      const [host, port] = entry.split(":");
      return { host, port: Number(port ?? 6379) || 6379 };
    });
}

/** Caché del ranking (patrón cache-aside). Un fallo de caché nunca debe tumbar una petición. */
export interface Cache {
  get(key: string): Promise<string | null>;
  set(key: string, value: string, ttlSeconds: number): Promise<void>;
  del(key: string): Promise<void>;
  ping(): Promise<void>;
  close(): Promise<void>;
}

export class RedisCache implements Cache {
  private readonly client: Redis;

  constructor(url: string, sentinels: SentinelAddress[] = [], masterName = "jokerarena-master") {
    const options = {
      lazyConnect: false,
      // Si Redis no está disponible, fallar rápido en vez de encolar comandos.
      enableOfflineQueue: false,
      maxRetriesPerRequest: 1,
      connectTimeout: 3_000,
      retryStrategy: (times: number) => Math.min(times * 500, 5_000),
    };
    this.client = sentinels.length > 0
      ? new Redis({ ...options, sentinels, name: masterName })
      : new Redis(url, options);
    // Sin este listener ioredis imprime "Unhandled error event" en cada reintento.
    this.client.on("error", () => undefined);
  }

  async get(key: string): Promise<string | null> {
    return this.client.get(key);
  }

  async set(key: string, value: string, ttlSeconds: number): Promise<void> {
    await this.client.set(key, value, "EX", ttlSeconds);
  }

  async del(key: string): Promise<void> {
    await this.client.del(key);
  }

  async ping(): Promise<void> {
    await this.client.ping();
  }

  async close(): Promise<void> {
    this.client.disconnect();
  }
}
