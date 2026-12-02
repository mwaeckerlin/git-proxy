# Run by tests/run-e2e.sh through `rails runner` in the webservice of the
# GitLab CE of the test stack: a personal access token of root for git over http, and the
# private project root/private with a README. Prints the token on the line
# TOKEN=<token>, which the script reads and hands to the proxy as a secret.
user = User.find_by_username('root')
# GitLab sends every sign-in to its initial setup page while the password of root was made by the
# migrations; a password nobody knows ends that, and the token below is the only access of the tests
if user.respond_to?(:password_automatically_set) && user.password_automatically_set
  password = SecureRandom.hex(24)
  user.password = password
  user.password_confirmation = password
  user.password_automatically_set = false
  user.save!
end
organization = defined?(Organizations::Organization) ? Organizations::Organization.first : nil
attributes = { scopes: %w[read_repository write_repository], name: 'git-proxy', expires_at: 7.days.from_now }
attributes[:organization] = organization if organization && PersonalAccessToken.column_names.include?('organization_id')
token = user.personal_access_tokens.create!(attributes)
# a second attempt finds the project of the first one
project = Project.find_by_full_path('root/private')
unless project
  params = { name: 'private', path: 'private', namespace_id: user.namespace.id,
             visibility_level: Gitlab::VisibilityLevel::PRIVATE, initialize_with_readme: true }
  params[:organization_id] = organization.id if organization
  project = Projects::CreateService.new(user, params).execute
  raise "project root/private: #{project.errors.full_messages.join(', ')}" unless project.persisted?
end
# a project created while gitaly restarts stays without its README; the
# clone test expects it
branch = project.default_branch || 'main'
project.create_repository unless project.repository.exists?
project.repository.expire_all_method_caches
unless project.repository.blob_at(branch, 'README.md')
  project.repository.create_file(user, 'README.md', "# private\n", message: 'Add README', branch_name: branch)
  project.repository.expire_all_method_caches
end
raise "project root/private has no README.md on #{branch}" unless project.repository.blob_at(branch, 'README.md')
puts "TOKEN=#{token.token}"
