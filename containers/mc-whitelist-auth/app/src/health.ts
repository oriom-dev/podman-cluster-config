// Container health check: the public and internal ports answer and reach the database.
const ports = [process.env.MCA_PUBLIC_PORT ?? '3000', process.env.MCA_INTERNAL_PORT ?? '3001'];
try {
  for (const port of ports) {
    const res = await fetch(`http://127.0.0.1:${port}/healthz`, { signal: AbortSignal.timeout(5000) });
    if (!res.ok) throw new Error(`port ${port}: ${res.status}`);
  }
  process.exit(0);
} catch (e) {
  console.error(String(e));
  process.exit(1);
}
