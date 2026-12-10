import { createHandler } from "./handler.ts";

Deno.serve(createHandler({
  projectUrl: Deno.env.get("SUPABASE_URL"),
  publishableKeys: Deno.env.get("SUPABASE_PUBLISHABLE_KEYS"),
  anonKey: Deno.env.get("SUPABASE_ANON_KEY"),
}));
