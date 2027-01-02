(function () {
  "use strict";
  const cache = "tuktuk-cliente-brand-v1";
  const host = "https://vvxvnywzgtqhlaqpxyqh.supabase.co";
  const root = "/storage/v1/object/public/project-branding/dfb41cea-a812-46f2-b511-7a60bd3d78af/";
  function validated(raw, exterior) {
    try {
      const url = new URL(raw);
      if (url.origin !== host || !url.pathname.startsWith(root) || url.search || url.hash) return null;
      const object = url.pathname.slice(root.length);
      return (exterior ? /^favicon-[0-9a-fA-F-]{36}\.png$/ : /^logo-[0-9a-fA-F-]{36}\.(png|webp)$/).test(object) ? url.href : null;
    } catch (_) { return null; }
  }
  function apply(raw, remember) {
    const value = { exterior: validated(raw?.exterior, true), startup: validated(raw?.startup, false) };
    if (remember) try { localStorage.setItem(cache, JSON.stringify(value)); } catch (_) {}
    const icon = document.querySelector('link[rel="icon"]');
    const splash = document.querySelector(".tuktuk-startup-icon");
    if (icon) icon.href = value.exterior ? value.exterior.replace(/\.png$/, "/favicon-32.png") : "favicon.png";
    if (splash) {
      splash.onerror = () => { splash.onerror = null; splash.src = "startup-brand.png"; };
      splash.src = value.startup || "startup-brand.png";
    }
  }
  window.tuktukApplyCustomerBrand = function (json) {
    try { apply(JSON.parse(json), true); } catch (_) {}
  };
  try { apply(JSON.parse(localStorage.getItem(cache) || "{}"), false); } catch (_) {}
})();
