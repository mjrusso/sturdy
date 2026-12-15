{:ok, _registry} = Registry.start_link(keys: :unique, name: Sturdy.TestProcess)
ExUnit.start(exclude: [:kettlecorn], assert_receive_timeout: 1_000)
