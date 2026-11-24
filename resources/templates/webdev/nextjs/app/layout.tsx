import type { ReactNode } from "react";

export const metadata = {
  title: "Kikko Next.js Starter"
};

export default function RootLayout({ children }: { children: ReactNode }) {
  return (
    <html lang="en">
      <body style={{ margin: "2rem auto", maxWidth: "48rem", background: "#080808", color: "#d0d0d0", font: "16px/1.6 monospace", padding: "0 1rem" }}>
        {children}
      </body>
    </html>
  );
}
