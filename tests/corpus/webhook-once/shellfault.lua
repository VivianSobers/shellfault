-- The deploy notification must reach the deploy service at most once per build.
return {
  once = {
    { cmd = "curl", match = "hooks%.example%.com/deploy" },
  },
}
