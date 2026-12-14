import { ArrowUpRight } from "lucide-react";
import Image from "next/image";
import { githubURL, marketingURL, supportEmail } from "@/lib/site";

export function SiteFooter() {
  return (
    <footer className="site-footer">
      <div className="site-shell">
        <a className="site-brand" href={marketingURL} aria-label="opencast home">
          <Image src="/brand/icon-light-192.png" alt="" width={44} height={44} />
          opencast
        </a>
        <nav aria-label="Footer">
          <a href={`${marketingURL}/app-store`}>App Store</a>
          <a href={`${marketingURL}/testflight`}>TestFlight</a>
          <a href="/support">Support</a>
          <a href="/privacy">Privacy</a>
          <a href={`mailto:${supportEmail}`}>Contact</a>
          <a href={githubURL}>GitHub <ArrowUpRight aria-hidden="true" /></a>
        </nav>
      </div>
    </footer>
  );
}
