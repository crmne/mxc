# frozen_string_literal: true

require 'find'

module MXC
  # What a Linux sandbox shares from the host without being asked, and the check that
  # none of it is private to the user who runs the sandbox.
  #
  # A sandbox runs as that user, so permissions do not keep it out of that user's
  # files. A file this user can read and other users cannot is the shape of a secret
  # mounted for the application, such as a cloud key under /etc, and a sandbox refuses
  # to start while one sits in a path it shares.
  module SharedFiles # :nodoc:
    ETC = '/etc'
    WHOLE = %w[/ /etc /private /private/etc].freeze
    # The trees MXC's Bubblewrap and Landlock backends share whole, read-only
    # (BASELINE_RO_BIND_PATHS in mxc-sdk's bwrap_command.rs).
    SYSTEM_TREES = %w[/bin /sbin /lib /lib32 /lib64 /libx32 /usr/bin /usr/sbin /usr/lib /usr/lib32 /usr/lib64
                      /usr/libexec /usr/share /run/NetworkManager /run/resolvconf /run/systemd/resolve].freeze
    MOUNTINFO = '/proc/self/mountinfo'
    SHOWN = 3
    REMEDIATION = 'Move the files out of the paths a sandbox shares, for example to /run/secrets, make them ' \
                  'unreadable to this user, or name them in denied. A sandbox runs as this user, so it can ' \
                  'read anything this user can in the paths it shares'
    @system_scan = {}
    @lock = Mutex.new

    module_function

    # Returns the entries under +root+ a sandbox shares, as absolute paths, for the
    # names in Native::SHARED_ETC that exist. A * in the last component matches any
    # run of characters in one entry's name.
    def etc_entries(root = ETC)
      Native::SHARED_ETC.flat_map { |name| expand(root, name) }
                        .select { |path| File.symlink?(path) || File.exist?(path) }
    end

    # Returns the regular files in the shared entries under +root+ that this user can
    # read and other users cannot. Symlinks are not followed; their targets are
    # checked where they are shared.
    def private_files(root = ETC)
      return [] unless root

      etc_entries(root).flat_map { |entry| private_files_in(entry) }.uniq
    end

    # Returns the private files in the system trees. The trees come from the image or
    # the distribution and do not change while a process runs, so each is walked once
    # per process; a mount beneath one, where an operator would add a file at run
    # time, is walked on every call.
    def system_private_files(trees = SYSTEM_TREES, mountinfo: MOUNTINFO)
      roots = trees.select { |tree| File.directory?(tree) }.map { |tree| File.realpath(tree) }.uniq
      scanned = roots.flat_map { |root| @lock.synchronize { @system_scan[root] ||= private_files_in(root).freeze } }
      (scanned + mounts_beneath(roots, mountinfo).flat_map { |mount| private_files_in(mount) }).uniq
    end

    # Returns an UnsupportedError naming the private files a sandbox would share, or
    # nil. +root+ is the /etc whose listed entries are checked, or nil when all of it
    # is shared on purpose. Files beneath a +denied+ path are hidden, so they count
    # for nothing.
    def problem(root = ETC, trees: SYSTEM_TREES, denied: [], mountinfo: MOUNTINFO)
      found = (private_files(root) + system_private_files(trees, mountinfo:)).uniq
      found.reject! { |path| denied.any? { |hidden| path == hidden || path.start_with?("#{hidden.chomp('/')}/") } }
      return if found.empty?

      shown = found.first(SHOWN).join(', ')
      shown += " and #{found.size - SHOWN} more" if found.size > SHOWN
      UnsupportedError.new("A sandbox would share files that only this user can read: #{shown}",
                           code: :private_files_shared, remediation: REMEDIATION)
    end

    def forget
      @lock.synchronize { @system_scan.clear }
    end

    SCOPES = %i[minimal all].freeze

    # Returns a system_config setting as a symbol, :minimal for nil.
    def scope(value)
      scope = (value || :minimal).to_sym
      return scope if SCOPES.include?(scope)

      raise ArgumentError, "system_config must be :minimal, :all or nil, got #{value.inspect}"
    end

    # The paths a system_config setting adds to the readable ones.
    def grants(system_config)
      system_config == :all && Preflight.linux? ? [ETC] : []
    end

    # Raises when +paths+ would share all of /etc, or the system_config and denied
    # settings would share a file only this user can read.
    def check!(paths, system_config:, denied:)
      refuse_whole!(paths)
      found = problem_for(system_config:, denied:)
      raise found if found
    end

    # Returns the problem for a sandbox's settings on this host, or nil: none
    # outside Linux, and no /etc check when all of /etc is shared on purpose.
    def problem_for(system_config:, denied:)
      return unless Preflight.linux?

      problem(system_config == :minimal ? ETC : nil, denied:)
    end

    # Raises unless /etc is shared whole only through system_config.
    def refuse_whole!(paths)
      whole = paths.find { |path| whole?(path.tr('\\', '/')) }
      return unless whole && !Preflight.windows?

      raise ArgumentError, "#{whole.inspect} would share the whole of /etc, including what this user can read " \
                           'there. Share the files you need by name, or use with_system_config(:all) to share all of it'
    end

    def whole?(path)
      WHOLE.include?(path.chomp('/').then { |trimmed| trimmed.empty? ? '/' : trimmed })
    end

    def expand(root, name)
      directory, leaf = File.split(name)
      parent = directory == '.' ? root : File.join(root, directory)
      return [File.join(parent, leaf)] unless leaf.include?('*')

      Dir.children(parent).sort.filter_map { |child| File.join(parent, child) if matches?(leaf, child) }
    rescue SystemCallError
      []
    end

    # A * matches one or more characters of a single name.
    def matches?(pattern, name)
      prefix, suffix = pattern.split('*', 2)
      name.length > prefix.length + suffix.length && name.start_with?(prefix) && name.end_with?(suffix)
    end

    # Mount points strictly beneath one of +roots+, from mountinfo's fifth field.
    def mounts_beneath(roots, mountinfo)
      File.foreach(mountinfo).filter_map do |line|
        point = line.split[4]&.gsub(/\\([0-7]{3})/) { Regexp.last_match(1).to_i(8).chr }
        point if point && roots.any? { |root| point.start_with?("#{root}/") }
      end.uniq
    rescue SystemCallError
      []
    end

    def private_files_in(entry)
      found = []
      Find.find(entry) do |path|
        stat = File.lstat(path)
        Find.prune if stat.directory? && !(File.readable?(path) && File.executable?(path))
        found << path if private?(path, stat)
      rescue SystemCallError
        Find.prune
      end
      found
    end

    # A regular file this user can read and other users cannot.
    def private?(path, stat)
      stat.file? && stat.mode.nobits?(0o004) && File.readable?(path)
    end
  end
end
