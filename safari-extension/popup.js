const $ = (id) => document.getElementById(id);

async function show() {
  // Asking the background fills in the relay and key built into the app.
  await browser.runtime.sendMessage({ type: "settings" }).catch(() => {});
  const s = await browser.storage.local.get(["relay", "key", "queue", "lastOk", "lastError"]);
  $("relay").value = s.relay || "";
  $("key").value = s.key || "";
  let host = "";
  try { host = new URL(s.relay).host; } catch (_) {}
  $("summary").textContent = host && s.key ? `Sending to ${host}` : "No relay built into this app build";
  const lines = [`Waiting to upload: ${(s.queue || []).length}`];
  lines.push(`Last upload: ${s.lastOk ? new Date(s.lastOk).toLocaleString() : "never"}`);
  if (s.lastError) lines.push(`Last error: ${s.lastError}`);
  $("status").textContent = lines.join("\n");
}

$("save").addEventListener("click", async () => {
  let relay = $("relay").value.trim();
  let key = $("key").value.trim();
  try {
    // Accept the ingest URL as is: https://host/tt/ingest?key=...
    const u = new URL(relay);
    if (u.searchParams.get("key")) key = key || u.searchParams.get("key");
    relay = u.origin;
  } catch (_) {}
  // Empty fields fall back to the relay built into the app.
  await browser.storage.local.set({ relay, key });
  await browser.runtime.sendMessage({ type: "flush" }).catch(() => {});
  show();
});

show();
