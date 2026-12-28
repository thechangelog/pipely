# frozen_string_literal: true

# Turns the requested regions into one deploy per machine size, or refuses.
# Ruby standard library only; never contacts Fly.
#
#   ruby fly.io/release_plan.rb deploy TAG REGIONS   # shell-escaped flyctl args, one deploy per line
#   ruby fly.io/release_plan.rb describe TAG REGIONS # the same plan, for people
require 'shellwords'

class ReleasePlan
  Invalid = Class.new(StandardError)
  Group = Struct.new(:name, :regions, :cpu_kind, :cpus, :memory, :cache)

  # Varnish needs ~25% on top of its cache limit, up to ~370MB to track the
  # disk cache, and other processes need ~300MB. See docs/memory.md
  MAX_CACHE_SHARE = 0.5

  def initialize(tag, regions, env)
    @env = env
    @tag = tag
    raise Invalid, "invalid tag #{tag.inspect}" unless tag.to_s.match?(/\A[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}\z/)

    all = list('FLY_APP_REGIONS', fetch('FLY_APP_REGIONS'))
    hot = list('FLY_APP_REGIONS_HOT', fetch('FLY_APP_REGIONS_HOT'))
    wanted = list('regions', regions.to_s)
    reject_unknown('FLY_APP_REGIONS_HOT', hot, all)
    reject_unknown('regions', wanted, all)

    @groups = [group('hot', wanted & hot, 'HOT'), group('default', wanted - hot, 'DEFAULT')].reject { |g| g.regions.empty? }
  end

  def deploys
    @groups.map do |g|
      ['deploy', '--ha=false', "--image=#{image}", '--regions', g.regions.join(','),
       '--vm-cpu-kind', g.cpu_kind, '--vm-cpus', g.cpus.to_s, '--vm-memory', g.memory.to_s,
       '--env', "VARNISH_SIZE=#{g.cache}M", '--env', "VARNISH_FILE_SIZE=#{disk}G"]
    end
  end

  def describe
    ["App:   #{fetch('FLY_APP')}", "Image: #{image}"] + @groups.map do |g|
      "#{g.regions.join(', ')}: #{g.cpus} CPU, #{g.memory}MB memory, #{g.cache}MB memory cache, #{disk}GB disk cache"
    end
  end

  private

  def image
    "#{fetch('APP_IMAGE')}:#{@tag}"
  end

  def disk
    number('FLY_APP_DISK_SIZE') * 90 / 100
  end

  def group(name, regions, key)
    memory = number("FLY_APP_REGION_#{key}_MEM")
    cache = number("FLY_APP_REGION_#{key}_CACHE")
    if cache > memory * MAX_CACHE_SHARE
      raise Invalid, "#{name} cache of #{cache}MB is more than half of its #{memory}MB machines"
    end

    Group.new(name, regions, fetch("FLY_APP_REGION_#{key}_CPU_KIND"), number("FLY_APP_REGION_#{key}_CPU_NUM"), memory, cache)
  end

  def fetch(key)
    value = @env[key].to_s.strip
    raise Invalid, "#{key} is not set" if value.empty?

    value
  end

  def number(key)
    value = fetch(key)
    raise Invalid, "#{key} must be a positive whole number, got #{value.inspect}" unless value.match?(/\A[1-9]\d*\z/)

    value.to_i
  end

  def list(name, value)
    items = value.split(',', -1).map(&:strip)
    raise Invalid, "#{name} is empty or has an empty entry" if items.empty? || items.any?(&:empty?)
    raise Invalid, "#{name} lists a region twice" if items.uniq.size != items.size

    items
  end

  def reject_unknown(name, items, known)
    unknown = items - known
    raise Invalid, "#{name} has unknown regions: #{unknown.join(', ')}" if unknown.any?
  end
end

if $PROGRAM_NAME == __FILE__
  begin
    action, tag, regions = ARGV
    plan = ReleasePlan.new(tag, regions, ENV)
    case action
    when 'deploy' then puts(plan.deploys.map { |args| Shellwords.join(args) })
    when 'describe' then puts plan.describe
    else raise ReleasePlan::Invalid, "unknown action #{action.inspect}"
    end
  rescue ReleasePlan::Invalid => e
    abort "Release refused: #{e.message}"
  end
end
