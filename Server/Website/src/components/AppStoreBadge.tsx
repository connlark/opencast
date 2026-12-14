import Image from "next/image";

export function AppStoreBadge() {
  return (
    <a href="/app-store" className="app-store-badge">
      <Image
        src="/badges/app-store-badge-white.svg"
        alt="Download on the App Store"
        width={165}
        height={55}
        loading="eager"
      />
    </a>
  );
}
