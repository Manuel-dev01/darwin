import { NextResponse } from "next/server";
import { loadEvents } from "@/lib/events-server";

export const dynamic = "force-dynamic";
// the RPC fallback scans ~50 chunks; give it room instead of the platform default
export const maxDuration = 60;

export async function GET() {
  try {
    const payload = await loadEvents();
    return NextResponse.json(payload, { headers: { "Cache-Control": "public, s-maxage=120, stale-while-revalidate=600" } });
  } catch (e) {
    return NextResponse.json({ error: e instanceof Error ? e.message : String(e) }, { status: 502 });
  }
}
