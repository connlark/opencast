"use client";

import { Menu } from "lucide-react";
import { useEffect, useRef, type ReactNode } from "react";

export function MobileNav({ children }: { children: ReactNode }) {
  const menu = useRef<HTMLDetailsElement>(null);

  useEffect(() => {
    const closeOutside = (event: Event) => {
      const panel = menu.current;
      if (panel?.open && !event.composedPath().includes(panel)) panel.open = false;
    };
    document.addEventListener("pointerdown", closeOutside);
    document.addEventListener("focusin", closeOutside);
    return () => {
      document.removeEventListener("pointerdown", closeOutside);
      document.removeEventListener("focusin", closeOutside);
    };
  }, []);

  return (
    <details
      ref={menu}
      className="mobile-nav"
      onKeyDown={(event) => {
        if (event.key === "Escape") {
          event.currentTarget.open = false;
          event.currentTarget.querySelector("summary")?.focus();
        }
      }}
    >
      <summary className="menu-button" aria-label="Menu">
        <Menu aria-hidden="true" />
      </summary>
      <nav
        id="navigation"
        aria-label="Main"
        onClick={() => { if (menu.current) menu.current.open = false; }}
      >
        {children}
      </nav>
    </details>
  );
}
