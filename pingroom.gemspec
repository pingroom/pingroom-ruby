# frozen_string_literal: true

require_relative 'lib/pingroom/version'

Gem::Specification.new do |spec|
  spec.name        = 'pingroom'
  spec.version     = PingRoom::VERSION
  spec.authors     = ['PingRoom']

  spec.summary     = 'Official Ruby SDK for the PingRoom agent API.'
  spec.description = 'Send Pings, ask a human to approve or answer something and wait for the reply, ' \
                     'listen for inbound Pings, drive live status cards, set room metrics, upload ' \
                     'attachments, and verify PingRoom webhook signatures. Standard library only.'
  spec.homepage    = 'https://pingroom.io'
  spec.license     = 'MIT'

  spec.required_ruby_version = '>= 3.1'

  spec.metadata = {
    'homepage_uri' => spec.homepage,
    'source_code_uri' => 'https://github.com/pingroom/pingroom-ruby',
    'changelog_uri' => 'https://github.com/pingroom/pingroom-ruby/blob/main/CHANGELOG.md',
    'bug_tracker_uri' => 'https://github.com/pingroom/pingroom-ruby/issues',
    'rubygems_mfa_required' => 'true'
  }

  spec.files = Dir['lib/**/*.rb'] + %w[LICENSE README.md CHANGELOG.md]
  spec.require_paths = ['lib']
end
