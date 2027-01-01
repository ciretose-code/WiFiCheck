(() => {
  const STORAGE_KEY = "color-scheme";
  const VALID = new Set(["light", "dark"]);
  const darkQuery = window.matchMedia("(prefers-color-scheme: dark)");

  function readStored() {
    try {
      const value = localStorage.getItem(STORAGE_KEY);
      return value && VALID.has(value) ? value : null;
    } catch {
      return null;
    }
  }

  function writeStored(value) {
    try {
      if (value && VALID.has(value)) {
        localStorage.setItem(STORAGE_KEY, value);
      } else {
        localStorage.removeItem(STORAGE_KEY);
      }
    } catch {
      // Storage blocked; still apply in-memory via <meta>.
    }
  }

  function getMeta() {
    return document.querySelector('meta[name="color-scheme"]');
  }

  function getSystemScheme() {
    return darkQuery.matches ? "dark" : "light";
  }

  function getPreference() {
    const meta = getMeta();
    const content = meta ? meta.getAttribute("content") : "light dark";
    if (content === "light" || content === "dark") return content;
    return "system";
  }

  function getResolvedScheme() {
    const pref = getPreference();
    return pref === "system" ? getSystemScheme() : pref;
  }

  function syncButtons() {
    const pref = getPreference();
    const buttons = document.querySelectorAll("[data-theme-choice]");
    for (const btn of buttons) {
      const active = btn.getAttribute("data-theme-choice") === pref;
      btn.setAttribute("aria-pressed", active ? "true" : "false");
    }
  }

  function applyScheme(stored) {
    const meta = getMeta();
    const next = stored && VALID.has(stored) ? stored : "light dark";
    if (meta && meta.getAttribute("content") !== next) {
      meta.setAttribute("content", next);
    }
    syncButtons();
    window.dispatchEvent(
      new CustomEvent("ciretose-theme-change", {
        detail: { scheme: getResolvedScheme(), preference: getPreference() },
      }),
    );
  }

  // Apply synchronously before first paint to avoid FOUC.
  applyScheme(readStored());

  function setScheme(choice) {
    const nextStored = VALID.has(choice) ? choice : null;
    writeStored(nextStored);
    applyScheme(nextStored);
  }

  window.CIRETOSE_THEME = {
    getPreference,
    getResolvedScheme,
    setScheme,
  };

  window.addEventListener("storage", (event) => {
    if (event.key === STORAGE_KEY || event.key === null) {
      applyScheme(readStored());
    }
  });

  darkQuery.addEventListener("change", () => {
    if (getPreference() === "system") {
      window.dispatchEvent(
        new CustomEvent("ciretose-theme-change", {
          detail: { scheme: getResolvedScheme(), preference: "system" },
        }),
      );
    }
  });

  document.addEventListener("DOMContentLoaded", () => {
    syncButtons();
    const buttons = document.querySelectorAll("[data-theme-choice]");
    for (const btn of buttons) {
      btn.addEventListener("click", () => {
        const choice = btn.getAttribute("data-theme-choice") || "system";
        setScheme(choice);
      });
    }
  });
})();
