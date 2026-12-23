# frozen_string_literal: true

require 'test_helper'
require 'fileutils'

module MXC
  class SharedFilesTest < Minitest::Test
    def setup
      super
      skip 'file modes do not apply on Windows' if Preflight.windows?
      @etc = Dir.mktmpdir('mxc-etc')
    end

    def teardown
      FileUtils.remove_entry(@etc) if @etc
      super
    end

    def test_the_list_comes_from_the_library_and_leaves_secrets_out
      assert_predicate Native::SHARED_ETC, :frozen?
      assert_includes Native::SHARED_ETC, 'ld.so.cache'
      assert_includes Native::SHARED_ETC, 'ssl/certs'
      %w[shadow sudoers ssh ssl ssl/private pki/tls/private machine-id environment profile.d gitconfig].each do |name|
        refute_includes Native::SHARED_ETC, name
      end
      Native::SHARED_ETC.each { |name| refute name.start_with?('/') || name.include?('..'), name }
    end

    def test_entries_are_the_listed_names_that_exist_with_patterns_expanded
      write 'passwd', 0o644
      write 'myapp.conf', 0o644
      write 'ssl/certs/ca.pem', 0o644
      write 'ssl/private/key.pem', 0o600
      %w[java-21-openjdk java-openjdk javascript].each { |dir| FileUtils.mkdir_p(File.join(@etc, dir)) }

      entries = SharedFiles.etc_entries(@etc).map { |path| path.delete_prefix("#{@etc}/") }

      assert_equal %w[java-21-openjdk java-openjdk passwd ssl/certs], entries.sort
    end

    def test_a_file_only_this_user_can_read_in_a_shared_entry_is_found
      write 'ssl/certs/ca.pem', 0o644
      write 'ssl/certs/server.key', 0o600
      write 'fonts/conf.d/private.conf', 0o640
      write 'google-cloud/service-account.json', 0o600
      write 'ssl/private/key.pem', 0o600
      File.symlink(File.join(@etc, 'google-cloud/service-account.json'), File.join(@etc, 'ssl/certs/link.pem'))

      found = SharedFiles.private_files(@etc).map { |path| path.delete_prefix("#{@etc}/") }

      assert_equal %w[fonts/conf.d/private.conf ssl/certs/server.key], found.sort
    end

    def test_a_link_to_a_missing_file_holds_nothing_private
      write 'ssl/certs/server.key', 0o600
      FileUtils.mkdir_p(File.join(@etc, 'default'))
      File.symlink('../locale.conf', File.join(@etc, 'default/locale'))

      assert_includes SharedFiles.etc_entries(@etc), File.join(@etc, 'default/locale')
      assert_equal [File.join(@etc, 'ssl/certs/server.key')], SharedFiles.private_files(@etc)
    end

    def test_the_problem_names_the_files_and_says_what_to_do
      write 'passwd', 0o644

      assert_nil SharedFiles.problem(@etc, trees: [])

      %w[a b c d].each { |name| write "ssl/certs/#{name}.key", 0o600 }
      problem = SharedFiles.problem(@etc, trees: [])

      assert_kind_of UnsupportedError, problem
      assert_equal :private_files_shared, problem.code
      assert_includes problem.message, "#{@etc}/ssl/certs/a.key"
      assert_includes problem.message, 'and 1 more'
      assert_includes problem.remediation, '/run/secrets'
    end

    def test_a_system_tree_is_walked_once_and_a_mount_beneath_it_every_time
      write 'usr-share/app/key.json', 0o600
      # Trees are compared by their real paths, as /lib is /usr/lib on merged-usr
      # systems and macOS's temporary directory is under /private.
      tree = File.realpath(File.join(@etc, 'usr-share'))
      write 'usr-share/fonts/font.ttf', 0o644
      write 'usr-share/secrets/token', 0o644
      mountinfo = File.join(@etc, 'mountinfo')
      File.write(mountinfo, "36 35 0:1 / #{tree}/secrets rw - tmpfs tmpfs rw\n" \
                            "37 35 0:1 / /elsewhere rw - tmpfs tmpfs rw\n")
      SharedFiles.forget

      assert_equal ["#{tree}/app/key.json"], SharedFiles.system_private_files([tree], mountinfo:)

      File.chmod(0o600, File.join(tree, 'fonts/font.ttf'))
      File.chmod(0o600, File.join(tree, 'secrets/token'))

      assert_equal ["#{tree}/app/key.json", "#{tree}/secrets/token"],
                   SharedFiles.system_private_files([tree], mountinfo:)
    ensure
      SharedFiles.forget
    end

    def test_a_denied_path_hides_what_would_stop_the_run
      # Not resolved: a denied path names the file however the caller spells it.
      tree = File.join(@etc, 'usr-lib')
      write 'usr-lib/app/key.json', 0o600
      mountinfo = File.join(@etc, 'none')
      SharedFiles.forget

      assert_kind_of UnsupportedError, SharedFiles.problem(nil, trees: [tree], mountinfo:)
      assert_nil SharedFiles.problem(nil, trees: [tree], mountinfo:, denied: ["#{tree}/app"])
      assert_nil SharedFiles.problem(nil, trees: [tree], mountinfo:, denied: ["#{tree}/app/key.json"])
    ensure
      SharedFiles.forget
    end

    def test_the_trees_are_the_ones_the_library_shares
      assert_includes SharedFiles::SYSTEM_TREES, '/usr/share'
      assert_includes SharedFiles::SYSTEM_TREES, '/usr/lib'
      refute_includes SharedFiles::SYSTEM_TREES, '/usr/local'
      refute_includes SharedFiles::SYSTEM_TREES, '/usr'
    end

    def test_whole_names_the_paths_that_hold_all_of_etc
      %w[/ /etc /etc/ /private/etc].each { |path| assert SharedFiles.whole?(path), "#{path} holds all of /etc" }
      %w[/etc/gitconfig /etcetera /usr /home].each do |path|
        refute SharedFiles.whole?(path), "#{path} does not hold all of /etc"
      end
    end

    private

    def write(name, mode)
      path = File.join(@etc, name)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, 'x')
      File.chmod(mode, path)
    end
  end
end
