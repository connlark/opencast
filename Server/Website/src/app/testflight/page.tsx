import type { Metadata } from "next";
import { ArrowUpRight } from "lucide-react";
import { ActionLink } from "@/components/ActionLink";
import { SiteHeader } from "@/components/SiteHeader";
import { createPageMetadata } from "@/lib/metadata";
import { marketingURL, supportEmail, testFlightURL } from "@/lib/site";
import styles from "../help.module.css";

export const metadata: Metadata = createPageMetadata({
  title: "opencast TestFlight beta",
  description:
    "Join the opencast TestFlight beta and try upcoming podcast features on iPhone and iPad.",
  url: `${marketingURL}/testflight`,
});

export default function TestFlightPage() {
  return (
    <>
      <SiteHeader />
      <main className={`site-shell ${styles.layout}`}>
        <header className={styles.intro}>
          <h1 className="page-title">TestFlight beta</h1>
          <p className={styles.lead}>
            Try new opencast features on your iPhone or iPad before they
            reach the App Store.
          </p>
          <ActionLink href={testFlightURL}>
            Join on TestFlight <ArrowUpRight aria-hidden="true" />
          </ActionLink>
        </header>
        <section>
          <h2 className="text-2xl font-semibold tracking-tight">How to join</h2>
          <ol className={styles.steps}>
            <li>Open the invitation on the iPhone or iPad you’ll use for testing.</li>
            <li>Install Apple’s TestFlight app if you don’t have it yet.</li>
            <li>Accept the invitation and tap <strong>Install</strong> to get opencast.</li>
          </ol>
          <p className="mt-5 leading-relaxed text-muted">
            Beta builds can have bugs and unfinished features. Tell us what
            happened through TestFlight or email{" "}
            <a className="text-link" href={`mailto:${supportEmail}`}>
              {supportEmail}
            </a>
            .
          </p>
        </section>
      </main>
    </>
  );
}
