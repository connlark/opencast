import Link from "next/link";
import { ActionLink } from "@/components/ActionLink";
import { SiteHeader } from "@/components/SiteHeader";

export default function NotFound() {
  return (
    <>
      <SiteHeader />
      <main className="site-shell flex flex-1 flex-col items-start justify-center gap-6 py-20 sm:py-32">
        <p className="text-xl font-semibold text-accent">404</p>
        <h1 className="page-title">Page not found</h1>
        <p className="max-w-md text-lg leading-relaxed text-muted">
          Check the address or{" "}
          <Link href="/support" className="text-link">
            contact support
          </Link>{" "}
          if a link brought you here.
        </p>
        <ActionLink href="/">Back to opencast</ActionLink>
      </main>
    </>
  );
}
