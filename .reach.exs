# Each attempt runs the program from the top. Program code must use recorded
# calls for time, randomness, and external work.
program = ["Sturdy.Program", "Sturdy.Runtime", "Sturdy.Runtime.Program", "Sturdy.Runtime.Process"]

[
  layers: [
    program: program,
    key: "Sturdy.Key",
    host: [
      "Sturdy",
      "Sturdy.Application",
      "Sturdy.Branches",
      "Sturdy.Call",
      "Sturdy.Callback",
      "Sturdy.Check",
      "Sturdy.Handler",
      "Sturdy.Journal",
      "Sturdy.Journal.InvalidRecord",
      "Sturdy.Journal.Record",
      "Sturdy.Journal.Selection",
      "Sturdy.Options",
      "Sturdy.Preview",
      "Sturdy.Preview.Segment",
      "Sturdy.Replay",
      "Sturdy.Signal",
      "Sturdy.Worker",
      "Sturdy.Worker.Attempt",
      "Sturdy.Worker.Activation",
      "Sturdy.Runtime.Kettlecorn",
      "Sturdy.Runtime.Kettlecorn.*",
      "Sturdy.Store",
      "Sturdy.Store.*"
    ]
  ],
  deps: [
    forbidden: [
      {:program, :host},
      {:key, :program},
      {:key, :host}
    ]
  ],
  calls: [
    forbidden:
      for module <- program do
        {module,
         [
           "System.monotonic_time",
           "System.os_time",
           "System.system_time",
           "System.cmd",
           "DateTime.utc_now",
           "NaiveDateTime.utc_now",
           ":rand.*",
           ":os.*",
           "File.*"
         ]}
      end
  ],
  checks: [
    source_paths: ["lib"],
    layer_coverage: [require_all_modules: true, forbid_multiple_matches: true]
  ],
  smells: [strict: true]
]
