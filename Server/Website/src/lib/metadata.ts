import type { Metadata } from "next";
import { marketingURL } from "@/lib/site";
import card from "../../public/opengraph-image.jpg";

const socialImage = {
  url: new URL(card.src, marketingURL).href,
  width: card.width,
  height: card.height,
  alt: "The opencast player on an iPhone beside the app icon overlooking the lake.",
};

type PageMetadata = {
  title: string;
  shareTitle?: string;
  description: string;
  url: string;
};

export function createPageMetadata({
  title,
  shareTitle = title,
  description,
  url,
}: PageMetadata): Metadata {
  return {
    title,
    description,
    alternates: { canonical: url },
    openGraph: {
      title: shareTitle,
      description,
      url,
      siteName: "opencast",
      images: [socialImage],
      locale: "en_US",
      type: "website",
    },
    twitter: {
      card: "summary_large_image",
      title: shareTitle,
      description,
      images: [socialImage],
    },
    robots: {
      index: true,
      follow: true,
      googleBot: {
        index: true,
        follow: true,
        noimageindex: false,
        "max-video-preview": -1,
        "max-image-preview": "large",
        "max-snippet": -1,
      },
    },
  };
}
