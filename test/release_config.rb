# frozen_string_literal: true

# Release planning tests. `flyctl` and `op` are fakes that only record arguments:
# no credentials, no network, no production.
require 'fileutils'
require 'open3'
require 'shellwords'
require 'tmpdir'

ROOT = File.expand_path('..', __dir__)
INSTANCE = File.join(ROOT, 'fly.io/cdn-2025-12-06')
@checks = 0

def check(condition, message)
  raise message unless condition

  @checks += 1
end

config = File.read(File.join(INSTANCE, '.envrc')).scan(/^export (\w+)="?([^"\n]+)"?$/).to_h
HOT = %w[sjc lax iad fra nrt].freeze
DEFAULT = %w[dfw ord lhr cdg ams sin].freeze

run = lambda do |recipe, *args, env: {}, fail_on: 0|
  Dir.mktmpdir do |dir|
    log = File.join(dir, 'log')
    FileUtils.touch(log)
    File.write(File.join(dir, 'flyctl'), <<~SH)
      #!/usr/bin/env bash
      printf '%q ' "$@" >> "#{log}"; echo >> "#{log}"
      [ "$(wc -l < "#{log}")" -ne #{fail_on} ]
    SH
    File.write(File.join(dir, 'op'), "#!/usr/bin/env bash\ntouch \"$0.used\"\nwhile [ \"$1\" != -- ]; do shift; done; shift\nexec \"$@\"\n")
    FileUtils.chmod(0o755, [File.join(dir, 'flyctl'), File.join(dir, 'op')])
    vars = config.merge('FLYCTL_BIN' => File.join(dir, 'flyctl'), 'OP_BIN' => File.join(dir, 'op'),
                        'FLY_API_TOKEN' => 'fake', 'APP_IMAGE' => 'registry.test/pipely').merge(env)
    out, status = Open3.capture2e(vars, 'just', recipe, *args, chdir: INSTANCE)
    raise 'the real op was used' if File.size?(log) && !File.exist?(File.join(dir, 'op.used'))

    calls = File.readlines(log).map { |line| Shellwords.split(line) }
    [status.success?, calls, out]
  end
end

parse = lambda do |call|
  envs = call.each_cons(2).select { |a, _| a == '--env' }.map { |_, v| v.split('=', 2) }.to_h
  value = ->(flag) { call[call.index(flag) + 1] }
  { action: call.first, image: call.grep(/\A--image=/).first, regions: value.call('--regions').split(','),
    memory: value.call('--vm-memory'), cpus: value.call('--vm-cpus'), env: envs }
end
hot_shape = { 'VARNISH_SIZE' => '2000M', 'VARNISH_FILE_SIZE' => '180G' }
default_shape = { 'VARNISH_SIZE' => '600M', 'VARNISH_FILE_SIZE' => '180G' }

# Every region gets the settings for its own machine size
ok, calls, out = run.call('deploy', 'v9.9.9')
check(ok, "deploy failed: #{out}")
hot, default = calls.map(&parse)
check(calls.size == 2, "expected 2 deploys, got #{calls.size}")
check(hot[:regions].sort == HOT.sort && default[:regions].sort == DEFAULT.sort, 'wrong region groups')
check(hot[:env] == hot_shape && hot[:memory] == '4096' && hot[:cpus] == '2', "wrong hot settings #{hot}")
check(default[:env] == default_shape && default[:memory] == '2048' && default[:cpus] == '1', "wrong default settings #{default}")
check([hot, default].all? { |d| d[:action] == 'deploy' && d[:image] == '--image=registry.test/pipely:v9.9.9' }, 'wrong image')
check(calls.all? { |c| c.include?('--ha=false') }, 'deploy could add machines')
check(run.call('deploy', 'v9.9.9')[1] == calls, 'plan is not repeatable')

# One machine first
_, calls, = run.call('deploy', 'v9.9.9', 'dfw')
check(calls.map { |c| parse.call(c)[:regions] } == [%w[dfw]], 'a single region touched others')
check(parse.call(calls.first)[:env] == default_shape, 'single region got the wrong settings')

# Planning never calls Fly
ok, calls, out = run.call('deploy-plan', 'v9.9.9', 'iad,ord')
check(ok && calls.empty?, 'deploy-plan called flyctl')
check(out.include?('iad: 2 CPU, 4096MB memory, 2000MB memory cache') && out.include?('ord: 1 CPU, 2048MB memory, 600MB memory cache'), "unclear plan: #{out}")

# Anything unexpected is refused before the first call
[
  ['unknown region', ['v1', 'dfw,xyz'], {}],
  ['empty region', ['v1', 'dfw,,ord'], {}],
  ['no regions', ['v1', ''], {}],
  ['repeated region', ['v1', 'dfw,dfw'], {}],
  ['bad tag', ['v1 --now'], {}],
  ['oversized cache', ['v1', 'iad'], { 'FLY_APP_REGION_DEFAULT_CACHE' => '2867' }],
  ['old 70% cache', ['v1'], { 'FLY_APP_REGION_DEFAULT_CACHE' => '1433' }],
  ['bad cache', ['v1'], { 'FLY_APP_REGION_HOT_CACHE' => '2G' }],
  ['unknown hot region', ['v1'], { 'FLY_APP_REGIONS_HOT' => 'iad,xyz' }]
].each do |name, args, env|
  ok, calls, out = run.call('deploy', *args, env: env)
  check(!ok && calls.empty?, "#{name} was not refused: #{calls}")
  check(out.include?('Release refused:'), "#{name} failed for another reason: #{out}")
end

# Scaling existing machines has the same limits
ok, calls, out = run.call('scale-size', env: { 'FLY_APP_REGION_HOT_CACHE' => '2867' })
check(!ok && calls.empty? && out.include?('Release refused:'), "scale-size accepted an oversized cache: #{out}")
ok, calls, out = run.call('scale-size')
check(ok && calls.any?, "scale-size failed: #{out}")

# A failed deploy stops the rest
ok, calls, = run.call('deploy', 'v9.9.9', fail_on: 1)
check(!ok && calls.size == 1, 'deploy carried on after a failure')

# The CDN must point at the live app, and say which public host it serves
source = File.read(File.join(ROOT, 'dagger/main.go'))
default_app = source[%r{// \+default="([^"]*)"\s+appProxy string}, 1]
check(default_app == '5000:changelog-2026-06-14.fly.dev:changelog.com', "unexpected app proxy #{default_app}")
check(source.include?('WithEnvVariable("APP_HOST", m.AppProxy.Host)'), 'APP_HOST is not set')

puts "#{@checks} release configuration checks passed"
