# frozen_string_literal: true

require 'find'

module MXC
  # Finds the files in a tree that this user can read and other users cannot.
  module PrivateFiles # :nodoc:
    module_function

    # Mount points strictly beneath one of +roots+, from mountinfo's fifth field.
    def mounts_beneath(roots, mountinfo)
      File.foreach(mountinfo).filter_map do |line|
        point = line.split[4]&.gsub(/\\([0-7]{3})/) { Regexp.last_match(1).to_i(8).chr }
        point if point && roots.any? { |root| point.start_with?("#{root}/") }
      end.uniq
    rescue SystemCallError
      []
    end

    def within(entry)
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
