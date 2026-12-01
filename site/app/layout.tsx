import type { Metadata, Viewport } from "next";
import localFont from "next/font/local";
import type { ReactNode } from "react";
import "./globals.css";

const geistSans = localFont({
  src: "./fonts/geist-sans.woff2",
  weight: "100 900",
  variable: "--font-geist-sans",
});

const geistMono = localFont({
  src: "./fonts/geist-mono.woff2",
  weight: "100 900",
  variable: "--font-geist-mono",
});

const geistPixel = localFont({
  src: "./fonts/geist-pixel-line.woff2",
  weight: "400",
  variable: "--font-geist-pixel",
  adjustFontFallback: false,
});

export const metadata: Metadata = {
  title: "Moonpool — Micro-VMs for coding agents",
  description:
    "Moonpool is an open-source macOS library that runs each coding agent in its own Linux micro-VM.",
};

export const viewport: Viewport = { colorScheme: "dark" };

export default function RootLayout({ children }: { children: ReactNode }) {
  return (
    <html
      lang="en"
      className={`${geistSans.variable} ${geistMono.variable} ${geistPixel.variable}`}
    >
      {/* Browser extensions can add a class to body before React hydrates. */}
      <body suppressHydrationWarning>{children}</body>
    </html>
  );
}
