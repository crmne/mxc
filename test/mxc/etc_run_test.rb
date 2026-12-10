# frozen_string_literal: true

require 'test_helper'
require 'json'
require 'open3'
require 'rbconfig'

module MXC
  # What a Linux sandbox sees of the host's /etc. A container that mounts a key
  # for the application under /etc, owned by the application's user, is the case
  # this guards: the sandbox runs as that user, so permissions do not keep it out.
  class EtcRunTest < Minitest::Test
    SECRET = 'not-for-sandboxes'

    def setup
      super
      skip 'the sandbox shares /etc this way only on Linux' unless Preflight.linux?
      skip_unless_supported
    end

    def test_a_file_this_user_owns_under_etc_is_absent_unless_all_of_etc_is_shared
      skip 'needs unshare from util-linux' unless Preflight.executable?('unshare', ENV.fetch('PATH', ''))
      directory = unlisted_etc_directory
      skip 'no directory under /etc outside the shared list to mount over' unless directory

      Dir.mktmpdir('mxc-etc-secret') do |mounted|
        key = File.join(mounted, 'service-account.json')
        File.write(key, SECRET)
        File.chmod(0o600, key)
        seen = in_namespace_with(mounted, directory, File.join(directory, 'service-account.json'))

        refute_includes seen['minimal'], SECRET, 'a default sandbox must not read the key'
        assert_includes seen['all'], SECRET, 'the key must be readable once all of /etc is shared'
        refute_includes seen['all_denied'], SECRET, 'a denied path must win over all of /etc'
      end
    end

    def test_etc_holds_only_the_shared_entries
      result = begin
        MXC.run('ls -A /etc', backend: :bubblewrap)
      rescue UnsupportedError => e
        skip "Bubblewrap cannot run here: #{e.message}"
      end
      skip "Bubblewrap cannot run here: #{result.stderr}" unless result.success?

      result.stdout.split.each do |name|
        assert(Native::SHARED_ETC.any? { |entry| shared_or_on_the_way?(entry, name) },
               "/etc/#{name} must not be shared")
      end
      assert_equal File.read('/etc/passwd'), MXC.run('cat /etc/passwd', backend: :bubblewrap).stdout
    end

    def test_a_denied_path_that_does_not_exist_does_not_stop_the_sandbox
      result = MXC.run('echo started', denied: ['/usr/lib/mxc-absent/deeper', '/etc/mxc-absent'])

      assert_equal "started\n", result.stdout, result.stderr
    end

    private

    # A real directory under /etc that the sandbox does not share, to mount a
    # stand-in for the application's key over in a private mount namespace.
    def unlisted_etc_directory
      Dir.children('/etc').sort.map { |name| File.join('/etc', name) }.find do |path|
        name = File.basename(path)
        File.directory?(path) && !File.symlink?(path) &&
          Native::SHARED_ETC.none? { |entry| shared_or_on_the_way?(entry, name) }
      end
    end

    def shared_or_on_the_way?(entry, name)
      first = entry.split('/').first
      return File.fnmatch?(first, name) if first.include?('*')

      first == name
    end

    # Runs three sandboxes in a user and mount namespace where +source+ is
    # mounted over +target+, and returns what each read from +path+.
    def in_namespace_with(source, target, path)
      script = <<~RUBY
        path = ARGV.fetch(0)
        read = ->(sandbox) { sandbox.run("cat \#{path} 2>&1").stdout }
        puts JSON.generate(
          minimal: read.(MXC.sandbox),
          all: read.(MXC.sandbox.with_system_config(:all)),
          all_denied: read.(MXC.sandbox.with_system_config(:all).with_denied(File.dirname(path)))
        )
      RUBY
      command = ['unshare', '--user', '--map-root-user', '--mount', 'sh', '-c',
                 'mount --bind "$1" "$2" && shift 2 && exec "$@"', 'sh', source, target,
                 RbConfig.ruby, '-I', File.expand_path('../../lib', __dir__), '-rmxc', '-rjson', '-e', script, path]
      output, status = Open3.capture2e(*command)
      skip "cannot mount in a user namespace here: #{output}" unless status.success?

      JSON.parse(output.lines.last)
    end
  end
end
