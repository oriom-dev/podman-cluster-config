// Passkey forms on the challenge page. Uses @simplewebauthn/browser (webauthn.js).
'use strict';

(function () {
  const status = document.getElementById('status');
  const say = (text) => {
    if (status) status.textContent = text;
  };

  async function post(url, csrf, body) {
    const res = await fetch(url, {
      method: 'POST',
      credentials: 'same-origin',
      headers: { 'content-type': 'application/json', 'x-csrf-token': csrf },
      body: JSON.stringify(body)
    });
    let data = null;
    try {
      data = await res.json();
    } catch (_) {
      data = null;
    }
    if (!res.ok) throw new Error((data && data.error) || '処理に失敗しました。');
    return data;
  }

  function finish(text) {
    const main = document.querySelector('main');
    for (const el of Array.from(main.querySelectorAll('section, .note'))) el.remove();
    const p = document.createElement('p');
    p.className = 'notice';
    p.textContent = text;
    main.appendChild(p);
    say('');
  }

  for (const form of Array.from(document.querySelectorAll('form[data-passkey]'))) {
    form.addEventListener('submit', async (ev) => {
      ev.preventDefault();
      const lib = window.SimpleWebAuthnBrowser;
      if (!lib || !lib.browserSupportsWebAuthn()) {
        say('このブラウザはパスキーに対応していません。');
        return;
      }
      const base = form.dataset.base;
      const csrf = form.querySelector('[name=csrf]').value;
      const button = form.querySelector('button');
      button.disabled = true;
      say('処理中です…');
      try {
        let result;
        if (form.dataset.passkey === 'register') {
          const invite = form.querySelector('[name=invite]').value;
          const optionsJSON = await post(base + '/passkey/register/options', csrf, { invite: invite });
          const response = await lib.startRegistration({ optionsJSON: optionsJSON });
          result = await post(base + '/passkey/register/verify', csrf, { response: response });
        } else {
          const optionsJSON = await post(base + '/passkey/login/options', csrf, {});
          const response = await lib.startAuthentication({ optionsJSON: optionsJSON });
          result = await post(base + '/passkey/login/verify', csrf, { response: response });
        }
        finish(result.message);
      } catch (e) {
        say(e && e.name === 'NotAllowedError' ? 'パスキーの操作が取り消されました。' : (e && e.message) || '処理に失敗しました。');
        button.disabled = false;
      }
    });
  }
})();
