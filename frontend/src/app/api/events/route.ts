import { NextResponse } from "next/server";
import { loadEvents } from "@/lib/events-server";

export const dynamic = "force-dynamic";

export async function GET() {
  try {
    const payload = await loadEvents();
    return NextResponse.json(payload, { headers: { "Cache-Control": "public, s-maxage=20, stale-while-revalidate=120" } });
  } catch (e) {
    return NextResponse.json({ error: e instanceof Error ? e.message : String(e) }, { status: 502 });
  }
}
