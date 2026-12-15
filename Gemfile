source "https://rubygems.org"

gemspec

# standardapi 9.x isn't on RubyGems yet (it has 7.1.4), so pin a commit.
# This pins standardapi PR 108 (attribute-schemas, StandardAPI 9: Policies
# replace ACLs). Bump the ref deliberately when standardmcp needs newer
# standardapi changes, and drop this line once 9.0 is released (the gemspec's
# >= 9.0.0 then applies).
gem "standardapi", git: "https://github.com/waratuman/standardapi.git", ref: "85e5cacab4f89864cc165501e3fecfd2955c231e"

# standardapi 9 needs activerecord-sort 9 and activerecord-filter 10, which
# aren't on RubyGems yet either. Pin the heads of the release branches
# standardapi's own Gemfile tests against; drop these once they're released.
gem 'arel-extensions', git: 'https://github.com/malomalo/arel-extensions.git', ref: '7bee4c4a241c9ba7422226892c4c2736cee0f046'
gem 'activerecord-sort', git: 'https://github.com/malomalo/activerecord-sort.git', ref: 'a4dce9b9a25fcc51e87720f07822dd2768a2bbb8'
gem 'activerecord-filter', git: 'https://github.com/malomalo/activerecord-filter.git', ref: '4a5d373c39c677c4876ed1f33b7f9fd23ab91d0c'

# Pin minitest to 5.x until Rails is compatible with minitest 6.0's API changes
gem 'minitest', '~> 5.0'
