import type { Metadata } from "next";
import Link from "next/link";
import { ActionLink } from "@/components/ActionLink";
import { Question } from "@/components/Question";
import { SiteHeader } from "@/components/SiteHeader";
import { createPageMetadata } from "@/lib/metadata";
import { githubIssueURL, supportEmail, supportHost } from "@/lib/site";
import styles from "../help.module.css";

export const metadata: Metadata = createPageMetadata({
  title: "opencast support",
  description: "Support for the opencast podcast app.",
  url: `https://${supportHost}`,
});

export default function SupportPage() {
  return (
    <>
      <SiteHeader />
      <main className={`site-shell ${styles.layout}`}>
        <header className={styles.intro}>
          <h1 className="page-title">Support</h1>
          <p className={styles.lead}>
            Email us for help with opencast, bug reports, App Store questions,
            or privacy requests.
          </p>
          <ActionLink href={`mailto:${supportEmail}`}>{supportEmail}</ActionLink>
          <p>
            For a bug report, include your device, iOS or iPadOS version,
            opencast version, and the RSS URL if it’s a public feed.
          </p>
          <p>
            For public reports, you can also{" "}
            <a href={githubIssueURL} className="text-link">
              open an issue on GitHub
            </a>
            .
          </p>
        </header>

        <section aria-label="Common questions">
          <Question title="How do I bring my podcasts over?">
            <p>
              Export your subscriptions as an OPML file from your current
              player. In opencast, open <strong>Library › + › Import OPML
              File…</strong> and select that file.
            </p>
            <p>
              To add one show, choose <strong>Search for Podcasts</strong> or{" "}
              <strong>Add by Feed URL…</strong> in the same menu. Tap a
              search result to preview the show before you subscribe.
            </p>
          </Question>

          <Question title="Why did ad skips stop working?">
            <p>
              Automatic skips need the exact download that opencast checked.
              If you removed the file, open the episode menu and choose{" "}
              <strong>Detect Ads Again</strong> in version 2026.11.3 or later.
              This downloads the episode and runs a new analysis.
            </p>
            <p>
              If the breaks are marked but you still hear them, check that{" "}
              <strong>Auto-Skip Promos &amp; Ads</strong> is on in{" "}
              <strong>Settings › Ad Skipping</strong>. opencast leaves
              uncertain breaks marked for you to skip by hand.
            </p>
            <p>
              Detect Ads and Chapters &amp; Summary work without a key through
              December 31, 2026. After that, each install gets five free
              analyses across both features. For more, add a Google Gemini or
              OpenAI key in <strong>Settings › AI Services</strong>. Your
              provider bills you for requests made with your key.
            </p>
          </Question>

          <Question title="What syncs between my iPhone and iPad?">
            <p>
              With iCloud on, your subscriptions, listening progress, and
              playlists sync between devices. Each show’s speed, intro and outro
              skips, and automatic queue setting sync too. The Up Next queue
              itself, downloads, transcripts and private notes stay on each device.
            </p>
            <p>
              If you see duplicate entries after a sync, go to{" "}
              <strong>Settings › Diagnostics › Repair Sync Duplicates</strong>.
            </p>
          </Question>

          <Question title="How do I use Remote Transcription?">
            <p>
              Open the episode menu and choose <strong>Transcribe Remotely</strong>.
              opencast shows the estimated time and your credit balance before
              you start. This optional service is separate from free on-device
              transcription.
            </p>
            <p>
              If Remote Transcription is unavailable, go to{" "}
              <strong>Settings › Credits › Try Again</strong>. If it still
              can’t connect, check your network connection and make sure you’re
              signed in to the App Store.
            </p>
          </Question>

          <Question title="How do I recover credits or request a refund?">
            <p>
              In <strong>Settings › Credits</strong>, choose{" "}
              <strong>Refresh Purchases</strong> to update your balance or{" "}
              <strong>Request a Refund</strong> to open Apple’s refund form.
              Credits follow your App Store account.
            </p>
            <p>
              If a job is stuck or you need help with a missing credit,
              purchase, or refund,{" "}
              <a href={`mailto:${supportEmail}`} className="text-link">
                email support
              </a>{" "}
              with your opencast version and the approximate time it happened.
              Don’t send App Store credentials or signed transaction data.
            </p>
          </Question>

          <Question title="Where are Recap and Ask?">
            <p>
              On a device that supports Apple Intelligence, open an episode’s
              transcript and tap <strong>Transcript Options</strong>. Recap
              covers the last five minutes or everything so far. Ask answers
              questions and links to the exact moments in the episode.
            </p>
            <p>
              Apple’s Private Cloud Compute receives passages of the transcript
              and doesn’t store them. The results stay on your device. Neither
              feature sends audio, uses an opencast server, or spends
              transcription minutes.
            </p>
            <p>
              If Apple’s model declines a passage, opencast shows a notice
              without retrying. To turn off both features, disable Apple
              Intelligence in your device’s Settings.{" "}
              <Link href="/privacy#recap-and-ask" className="text-link">
                Privacy policy for Recap and Ask
              </Link>
              .
            </p>
          </Question>

          <Question title="How do I make a playlist from one show?">
            <p>
              On devices with Apple Intelligence, open a show with at least
              three episodes. Choose <strong>Podcast Actions › Apple Intelligence ·
              Beta › Make a Playlist…</strong>. You can also start in{" "}
              <strong>Playlists › Add › With AI · Beta</strong> and pick the show.
              Earlier versions call this section Apple Intelligence · Beta.
            </p>
            <p>
              Describe a playlist or tap <strong>Suggest Groups</strong>. Review
              the drafts, rename them, reorder or remove episodes, and save the
              ones you want as ordinary playlists.
            </p>
            <p>
              Apple’s Private Cloud Compute receives your request, the show’s name,
              and episode titles, dates, lengths, and short descriptions. It
              receives no audio or transcripts. No opencast server is involved.
            </p>
            <p>
              This feature is in beta. If Apple’s model declines a request,
              opencast retries once. You can try again or tap{" "}
              <strong>Try a Simpler Answer</strong> to request only episode
              numbers. opencast then names the playlists on your device.{" "}
              <Link href="/privacy#ai-playlists" className="text-link">
                Privacy policy for Make a Playlist
              </Link>
              .
            </p>
          </Question>

          <Question title="Can I build a playlist across all my shows?">
            <p>
              In version 2026.12.1 or later, save your Google Gemini or OpenAI
              key in <strong>Settings › AI Services</strong>. Google requires
              billing on your project. Choose{" "}
              <strong>Playlists › Add › With AI · Beta › Build a Playlist…</strong>.
            </p>
            <p>
              Try “Catch me up on this week in under two hours.” You can watch
              each step, review the draft, request changes, and save a playlist
              or a smart playlist. Your provider typically charges a few cents
              per request, including changes. Free analyses don’t cover this
              feature.
            </p>
            <p>
              opencast asks permission once per provider. Your device sends
              your request, today’s date, and library details directly to the
              provider. These include titles, authors, languages, descriptions,
              dates, lengths, episode counts, which episodes you’ve started or
              played, and your playlists’ names and rules.
            </p>
            <p>
              Build a Playlist never sends audio, transcripts, feed addresses,
              or library links. No opencast server is involved.{" "}
              <Link href="/privacy#build-a-playlist" className="text-link">
                Privacy policy for Build a Playlist
              </Link>
              .
            </p>
          </Question>
        </section>
      </main>
    </>
  );
}
