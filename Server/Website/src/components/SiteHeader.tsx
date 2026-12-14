import { ArrowUpRight } from "lucide-react";
import Image from "next/image";
import { githubURL, marketingURL } from "@/lib/site";
import { MobileNav } from "./MobileNav";

export function SiteHeader({ home = false }: { home?: boolean }) {
  const root = home ? "" : marketingURL;
  const links = (
    <>
      <a href={`${root}/#features`}>Features</a>
      <a href={`${root}/#new`}>What’s new</a>
      <a href={`${root}/#faq`}>FAQ</a>
      <a href="/support">Support</a>
      <a href={githubURL}>GitHub <ArrowUpRight aria-hidden="true" /></a>
    </>
  );

  return (
    <header className={home ? "site-header site-header--home" : "site-header"}>
      <div className="site-shell">
        <a className="site-brand" href={home ? "#home" : marketingURL} aria-label="opencast home">
          <Image src="/brand/icon-light-192.png" alt="" width={50} height={50} loading="eager" />
          opencast
        </a>
        <nav className="desktop-nav" aria-label="Main">{links}</nav>
        <a className="get-app" href={`${root}/app-store`}>
          Get the app <ArrowUpRight aria-hidden="true" />
        </a>
        <MobileNav>{links}</MobileNav>
      </div>
    </header>
  );
}
