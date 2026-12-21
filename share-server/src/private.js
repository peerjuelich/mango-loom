// Browser and app derive a distinct key per upload. Only a keyed verifier is
// stored in D1. The proof is a credential and must never appear in a URL.
export function lockedPage(htmlPage, nonce, salt) {
  if (!/^[A-Za-z0-9-]{8,64}$/.test(salt)) throw new Error("Invalid recording salt");
  return htmlPage(200, "Private recording", `<main class="msg">
  <div class="lock">
    <div class="brand">Mango Loom</div>
    <h1>Private recording</h1>
    <p>Enter the password the sender shared with you.</p>
    <form id="unlock">
      <label for="password">Password</label>
      <input id="password" type="password" required autocomplete="current-password" maxlength="256" autofocus>
      <button>Watch recording</button>
      <p role="alert" class="err" id="error" hidden></p>
    </form>
  </div>
</main>
<script nonce="${nonce}">
const form = document.querySelector("form"), error = document.getElementById("error");
form.addEventListener("submit", async event => {
  event.preventDefault();
  const input = document.getElementById("password");
  const button = form.querySelector("button");
  button.disabled = true;
  error.hidden = true;
  try {
    const encoder = new TextEncoder();
    const key = await crypto.subtle.importKey("raw", encoder.encode(input.value.normalize("NFC")), "PBKDF2", false, ["deriveBits"]);
    const bits = await crypto.subtle.deriveBits({
      name: "PBKDF2", hash: "SHA-256", salt: encoder.encode("MangoLoom/v2/${salt}"), iterations: 600000
    }, key, 256);
    const proof = Array.from(new Uint8Array(bits), b => b.toString(16).padStart(2,"0")).join("");
    const response = await fetch(location.pathname, {
      method: "POST", headers: {"Content-Type": "application/json"}, body: JSON.stringify({proof}),
      credentials: "same-origin", cache: "no-store", redirect: "error"
    });
    if (response.ok || response.status === 410) { location.reload(); return; }
    error.textContent = response.status === 429 ? "Too many attempts. Try again in a minute."
      : response.status === 403 ? "Incorrect password. Try again." : "Unable to unlock the recording.";
    input.select();
  } catch { error.textContent = "Unable to unlock. Check your connection and reload."; }
  finally { button.disabled = false; error.hidden = false; }
});
</script>`, nonce);
}

function cookieName(url, slug) {
  return (url.protocol === "https:" ? "__Host-" : "") + "ml_" + slug;
}

export async function authorized(request, url, video, sign, equal) {
  if (!video.password_tag || video.status !== "ready" || video.expires_at <= Date.now()) return false;
  const prefix = cookieName(url, video.slug) + "=";
  const pair = (request.headers.get("Cookie") || "").split(";").map(s => s.trim()).find(s => s.startsWith(prefix));
  if (!pair) return false;
  const [expires, signature] = pair.slice(prefix.length).split(".");
  if (!signature || !/^\d{13}$/.test(expires) || Number(expires) <= Date.now() || Number(expires) > video.expires_at) return false;
  return equal(signature, await sign("session:" + video.slug + ":" + expires + ":" + video.password_tag));
}

export async function unlock(request, env, url, video, proof, sign, equal) {
  if (request.headers.get("Origin") !== url.origin ||
      !/^application\/json\b/i.test(request.headers.get("Content-Type") || "") ||
      typeof proof !== "string" || !/^[a-f0-9]{64}$/.test(proof)) return new Response(null, {status: 403});
  const now = Date.now();
  // One atomic, bounded counter per recording, including distributed attempts.
  const window = Math.floor(now / 60000);
  const result = await env.DB.prepare(`UPDATE videos SET attempts = CASE WHEN attempt_window = ? THEN attempts + 1 ELSE 1 END,
    attempt_window = ? WHERE id = ? AND status = 'ready' AND expires_at > ? AND (attempt_window != ? OR attempts < 10)`)
    .bind(window, window, video.id, now, window).run();
  if (!result.meta.changes) return new Response(null, {status: 429, headers: {"Retry-After":"60"}});
  if (!(await equal(video.password_tag, await sign("proof:" + video.client_ref + ":" + proof)))) {
    return new Response(null, {status: 403, headers: {"Cache-Control": "no-store"}});
  }
  const expires = Math.min(now + 4 * 3600 * 1000, Number(video.expires_at));
  const sig = await sign("session:" + video.slug + ":" + expires + ":" + video.password_tag);
  const cookie = cookieName(url, video.slug) + "=" + expires + "." + sig
    + "; HttpOnly; SameSite=Strict; Path=/; Max-Age=" + Math.ceil((expires - now) / 1000)
    + (url.protocol === "https:" ? "; Secure" : "");
  return new Response(null, {status: 204, headers: {"Set-Cookie": cookie, "Cache-Control": "no-store"}});
}
