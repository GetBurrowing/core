// The Goal page's slider controller (task 01a2cdeb-95e6 stage 4), built
// SEPARATELY from js/app.js (esbuild profile `goal_slider`) and fetched by
// js/hooks/space_goal.js through js/lib/load_island.js when a Goal page opens.
// app.js sits at its size ceiling (test/no_excalidraw_in_app_bundle_test.mjs).
import { GoalSliders } from "./lib/goal_slider.js"

if (typeof window !== "undefined") window.__burrow_goal_slider = { GoalSliders }
