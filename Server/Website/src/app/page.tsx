import { ArrowUpRight } from "lucide-react";
import localFont from "next/font/local";
import Image from "next/image";
import { AppIcons } from "@/components/AppIcons";
import { AppStoreBadge } from "@/components/AppStoreBadge";
import { InlineFilm } from "@/components/InlineFilm";
import { Landscape } from "@/components/Landscape";
import { Question } from "@/components/Question";
import { SkipSound } from "@/components/SkipSound";
import { SiteHeader } from "@/components/SiteHeader";
import { filmAssets } from "@/lib/films.generated";
import { screenshotAssets } from "@/lib/screenshots.generated";
import { githubURL } from "@/lib/site";

const zillaSlab = localFont({
  src: "./fonts/ZillaSlab-Bold-latin.woff2",
  weight: "700",
  display: "swap",
  adjustFontFallback: "Times New Roman",
  fallback: ["Georgia", "serif"],
});

const films = [
  {
    ...filmAssets.skip,
    title: "Ad skipping",
    copy: "See where the sponsor reads start and end. Jump past them automatically, or undo a skip with one tap.",
    description: "The player skips a 30-second sponsor read. The transcript marks the break in orange. Tapping Undo plays it again.",
  },
  {
    ...filmAssets.search,
    title: "Transcript search",
    copy: "Remember one word? Search across your transcribed episodes, then tap the line to hear it again.",
    description: "Searching for “light” finds three episodes. The listener steps through matches in one transcript and taps a line to play from there.",
  },
  {
    ...filmAssets.sound,
    title: "Sound Lab",
    copy: "Swipe the cover to turn on Voice Boost for quiet hosts. Set a speed for each show and a sleep timer for tonight.",
    description: "The listener swipes the cover, turns on Voice Boost, sets this show to 1.5× speed and sets the timer to stop at the end of the episode.",
  },
  {
    ...filmAssets.queue,
    title: "Up Next",
    copy: "Swipe an episode in your Inbox to queue it. Want to hear it next? Drag it to the top.",
    description: "The listener swipes to queue three episodes from the Inbox, drags the last one to the top and presses play. Two episodes remain in Up Next.",
  },
] as const;

function Hero() {
  return (
    <section className="hero" id="home" aria-labelledby="headline">
      <Landscape>
        <picture>
          <source
            media="(max-width: 46rem)"
            srcSet="/brand/portrait-1652.webp 1652w, /brand/portrait-2832.webp 2832w"
            sizes="max(100vw, 46rem)"
          />
          <img
            src="/brand/twilight-3240.webp"
            srcSet="/brand/twilight-3240.webp 3240w, /brand/twilight-6480.webp 6480w"
            sizes="max(100vw, clamp(132rem, 177vw, 162rem))"
            width={3240}
            height={1080}
            alt=""
            fetchPriority="high"
          />
        </picture>
      </Landscape>
      <div className="site-shell hero-inner">
        <InlineFilm film={films[0]}>
          <h1 id="headline" className={zillaSlab.className} aria-label="A word from our spon— Ad skipped.">
            <span className="opening-quote">“</span>A word from<br />
            our spon<svg className="skip-wave" aria-hidden="true" viewBox="0 0 130 87" fill="currentColor">
              <path d="M0 4 Q0 1 3 1 H19 Q22 1 22 4 L13 16 V84 H9 V16 Z" />
              <path
                fill="none" stroke="currentColor" strokeWidth="5" strokeLinecap="round"
                d="M24 49v7 M34 39v27 M44 31v43 M54 40v25 M64 45v15 M74 49v7 M84 51v3"
              />
              <path d="M96 42Q96 39 99 41L112 50V42Q112 39 115 41L128 51Q130 53 128 55L115 65Q112 67 112 64V56L99 65Q96 67 96 64Z" />
            </svg>
          </h1>
          <p>Let opencast skip the ads in your podcasts.</p>
        </InlineFilm>
      </div>
    </section>
  );
}

function Tour() {
  return (
    <section id="features" className="site-shell tour" aria-labelledby="tour-title">
      <h2 id="tour-title">Inside opencast</h2>
      <div className="films" id="screens">
        {films.map((item) => (
          <article key={item.src}>
            <InlineFilm film={item} />
            <p>{item.copy}</p>
          </article>
        ))}
      </div>
    </section>
  );
}

function Updates() {
  return (
    <section className="updates" id="new" aria-labelledby="new-title">
      <div className="site-shell">
        <div className="devices">
          <picture>
            <img
              {...screenshotAssets.library}
              alt="The iPad library in grid view"
              sizes="(min-width: 1240px) 490px, (min-width: 800px) 39vw, 80vw"
              loading="lazy"
            />
          </picture>
          <Image
            className="queue"
            src="/tour/up-next.webp"
            width={784}
            height={1600}
            alt="An iPhone queue with three episodes ready to play"
          />
        </div>
        <div className="releases">
          <h2 id="new-title">What’s new</h2>
          <h3>Listen before you subscribe</h3>
          <p>
            Open a show from search to see how often it publishes, browse its archive
            and play the latest episode. Only the shows you pick go into your library.
          </p>
          <h3>Build a playlist in your own words</h3>
          <p>
            “Catch me up on this week in under two hours.” Review a list of
            episodes or a smart playlist that updates itself. Ask for changes
            before saving. This beta uses your own paid Google or OpenAI key.
          </p>
          <h3>Scan new downloads for ads</h3>
          <p>
            Pick a show to download new episodes when you refresh, on Wi-Fi by
            default. Turn on ad detection for those downloads to scan them
            before you press play. Each scan uses your key or the free trial.
          </p>
          <h3>Give ad skips a sound</h3>
          <p>
            Choose one of four short sounds or add your own. <SkipSound />
          </p>
          <a className="text-link" href={`${githubURL}/releases`}>
            All release notes <ArrowUpRight aria-hidden="true" />
          </a>
        </div>
      </div>
    </section>
  );
}

const questions = [
  {
    id: "pricing",
    question: "Can I bring my own API key?",
    answer: (
      <>
        <p>
          Yes. Use a Google Gemini or OpenAI API key for ad detection, generated
          chapters and summaries, or Build a Playlist. Your provider bills you directly.
        </p>
        <p>
          Ad detection, chapters and summaries are free to try without a key
          through December 31, 2026. Starting January 1, 2027, each install gets
          five free analyses in total. Build a Playlist always needs a paid key.
        </p>
        <p>
          Listening, downloads, manual and smart playlists, private iCloud sync
          and on-device transcription are free. There’s no subscription.
        </p>
        <p>
          Optional cloud transcription, including the transcription step of cloud
          ad detection, uses audio hours. Your App Store account gets one free
          hour. In the US you can buy one-time packs of 20 or 100 hours.
        </p>
      </>
    ),
  },
  {
    id: "skipping",
    question: "How does ad skipping work?",
    answer: (
      <p>
        Choose Detect Ads on an episode or turn it on for a show. opencast
        downloads the audio, makes a transcript and sends the text to an AI
        provider for analysis. Clear ad breaks skip automatically on the matching
        download. Less certain ones stay marked for you to decide. You can
        even choose a sound to play when a break skips.
      </p>
    ),
  },
  {
    id: "switch",
    question: "Can I bring my existing shows?",
    answer: (
      <p>
        Export an OPML file from your current player. In the opencast Library,
        tap + and choose Import OPML File. You can also paste an RSS feed
        address directly, or export your subscriptions again whenever you like.
      </p>
    ),
  },
  {
    id: "organize",
    question: "Can I make a smart playlist without AI?",
    answer: (
      <p>
        Yes. Give it rules, like unplayed episodes under 30 minutes that you’ve
        already downloaded. The list updates as your library changes. You can
        also archive episodes to clear your Inbox without marking them played.
      </p>
    ),
  },
  {
    id: "moments",
    question: "How do I save or share a moment?",
    answer: (
      <p>
        Leave a private note at the time you’re listening. You can search
        those notes later or export them. To send a friend an episode, share
        a link that starts at your spot. They can listen in their browser.
      </p>
    ),
  },
  {
    id: "chapters",
    question: "Can I catch up if I missed something?",
    answer: (
      <p>
        Jump to a chapter from the audio, feed or show notes, or follow along
        in the transcript. On supported devices, Apple Intelligence can recap
        the last five minutes or answer a question using transcript passages
        sent to Apple’s Private Cloud Compute. Tap a citation to hear the source.
      </p>
    ),
  },
  {
    id: "devices",
    question: "Where can I listen?",
    answer: (
      <p>
        opencast runs on iPhone and iPad with iOS or iPadOS 27.1 or later.
        Use CarPlay, stream over AirPlay or ask Siri to play a show by name.
        Your subscriptions, progress and playlists sync through your private
        iCloud. Downloads, notes and the Up Next queue stay on each device.
      </p>
    ),
  },
  {
    id: "privacy",
    question: "Who can see what I listen to?",
    answer: (
      <p>
        No opencast account, tracking SDKs or ads of our own. Podcast hosts
        receive requests for feeds and audio. Cloud transcription processes
        audio, while ad analysis uses transcript text and may include show
        and episode titles. The <a className="text-link" href="/privacy">privacy policy</a> lists
        what each service receives and how long it keeps it.
      </p>
    ),
  },
];

function Questions() {
  return (
    <section id="faq" className="site-shell questions" aria-labelledby="questions-title">
      <div>
        <h2 id="questions-title">Questions?</h2>
        <a className="text-link" href="/support">Get support <ArrowUpRight aria-hidden="true" /></a>
      </div>
      <div>
        {questions.map(({ id, question, answer }) => (
          <Question key={id} id={id} title={question} open={id === "pricing"}>
            {answer}
          </Question>
        ))}
      </div>
    </section>
  );
}

export default function HomePage() {
  return (
    <>
      <SiteHeader home />
      <main className="home">
        <Hero />
        <Tour />
        <Updates />
        <AppIcons />
        <Questions />
        <section className="closing" id="support-privacy">
          <Landscape night>
            <picture>
              <img
                src="/brand/nightfall-2430.webp"
                srcSet="/brand/nightfall-2430.webp 2430w, /brand/nightfall-4860.webp 4860w"
                sizes="max(100vw, 118rem)"
                width={2430}
                height={648}
                alt=""
                loading="lazy"
              />
            </picture>
          </Landscape>
          <Image src="/brand/icon-light-192.png" alt="" width={94} height={94} />
          <h2>opencast</h2>
          <p>Free and <a href={githubURL}>open source</a> for iPhone and iPad.</p>
          <AppStoreBadge />
        </section>
      </main>
    </>
  );
}
