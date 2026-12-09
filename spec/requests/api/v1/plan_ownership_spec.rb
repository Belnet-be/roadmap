# frozen_string_literal: true

require 'rails_helper'

# Who owns a plan created through POST /api/v1/plans. The DMP contact becomes the owner and must be
# an active user of the caller's organisation, matched on email address. Otherwise the request is
# refused and nothing is created. When the contact is someone else, the maker (the calling user,
# or the person named as an API client's contact) is co-owner and listed as principal
# investigator. The DMP contact never picks an account by ORCID iD, never invites anyone and never
# changes an existing user.
RSpec.describe 'Plan ownership through the API', type: :request do
  let!(:org_a) { create(:org) }
  let!(:org_b) { create(:org) }
  let!(:template) { create(:template, :publicly_visible, published: true, is_default: true) }
  let!(:orcid) do
    IdentifierScheme.find_by(name: 'orcid') ||
      create(:identifier_scheme, name: 'orcid', identifier_prefix: 'https://orcid.org/',
                                 context_count: 0, for_authentication: true, for_users: true,
                                 for_contributors: true)
  end

  # Belnet sets a new user's org from the email domain and falls back to Org.guest
  before do
    create(:org, abbreviation: 'guests') unless Org.guest.present?
    Ugent::OrgDomain.create!(name: 'institute-a.example', org: org_a)
    Ugent::OrgDomain.create!(name: 'institute-b.example', org: org_b)
  end

  let!(:alice) { api_user('alice@institute-a.example') }
  let!(:carol) { create(:user, email: 'carol@institute-a.example') }
  let!(:ben) { create(:user, email: 'ben@institute-b.example') }
  let!(:ben_orcid) do
    Identifier.create!(identifier_scheme: orcid, value: '0000-0002-1825-0097', identifiable: ben,
                       attrs: { 'provider' => 'orcid', 'uid' => '0000-0002-1825-0097' })
  end

  let(:json_headers) { { 'Content-Type' => 'application/json', 'Accept' => 'application/json' } }

  def api_user(email)
    user = create(:user, email: email, api_token: SecureRandom.uuid)
    user.perms << Perm.find_or_create_by(name: 'use_api')
    user
  end

  def token(credentials)
    post '/api/v1/authenticate', params: credentials.to_json, headers: json_headers
    JSON.parse(response.body)['access_token']
  end

  def user_token(user)
    token(grant_type: 'authorization_code', email: user.email, code: user.api_token)
  end

  def client_token(client)
    token(grant_type: 'client_credentials', client_id: client.client_id, client_secret: client.client_secret)
  end

  def create_plan(token:, contact:)
    dmp = { title: 'API ownership test', contact: contact,
            extension: [{ dmproadmap: { template: { id: template.id } } }] }
    post '/api/v1/plans', params: { total_items: 1, items: [{ dmp: dmp }] }.to_json,
                          headers: json_headers.merge('Authorization' => "Bearer #{token}")
  end

  def created_plan
    Plan.order(:id).last
  end

  def creators(plan)
    plan.roles.select(&:creator?).map(&:user)
  end

  def co_owners(plan)
    plan.roles.select { |role| role.administrator? && !role.creator? }.map(&:user)
  end

  def response_dmp
    JSON.parse(response.body)['items'].first['dmp']
  end

  # Email addresses of the contributors in the response with the principal investigator role
  def investigators
    response_dmp.fetch('contributor', [])
                .select { |contributor| Array(contributor['role']).any? { |role| role.end_with?('/investigation') } }
                .map { |contributor| contributor['mbox'] }
  end

  def everything_counted
    [Plan.count, User.count, ActionMailer::Base.deliveries.size]
  end

  context 'when a user creates a plan' do
    it 'makes a user of its organisation named as contact the owner and the caller co-owner' do
      create_plan(token: user_token(alice), contact: { name: 'Carol', mbox: carol.email })

      expect(response).to have_http_status(:created)
      expect(creators(created_plan)).to eq([carol])
      expect(co_owners(created_plan)).to eq([alice])
      expect(response_dmp.dig('contact', 'mbox')).to eq(carol.email)
      expect(investigators).to eq([alice.email])
    end

    it 'lets the co-owner read back the plan it made for someone else' do
      access_token = user_token(alice)
      create_plan(token: access_token, contact: { name: 'Carol', mbox: carol.email })
      get "/api/v1/plans/#{created_plan.id}",
          headers: json_headers.merge('Authorization' => "Bearer #{access_token}")

      expect(response).to have_http_status(:ok)
      expect(investigators).to eq([alice.email])
    end

    it 'adds the principal investigator role when the caller is already a contributor' do
      dmp = { title: 'API ownership test', contact: { name: 'Carol', mbox: carol.email },
              contributor: [{ name: 'Alice', mbox: alice.email, role: ['other'] }],
              extension: [{ dmproadmap: { template: { id: template.id } } }] }
      post '/api/v1/plans', params: { total_items: 1, items: [{ dmp: dmp }] }.to_json,
                            headers: json_headers.merge('Authorization' => "Bearer #{user_token(alice)}")

      expect(response).to have_http_status(:created)
      expect(created_plan.contributors.where(email: alice.email).count).to eq(1)
      expect(created_plan.contributors.find_by(email: alice.email)).to be_investigation
    end

    it 'owns the plan when the contact is the caller' do
      create_plan(token: user_token(alice), contact: { name: 'Alice', mbox: alice.email.upcase })

      expect(response).to have_http_status(:created)
      expect(created_plan.roles.map(&:user)).to eq([alice])
      expect(creators(created_plan)).to eq([alice])
      expect(investigators).to be_empty
    end

    it 'refuses a contact who is a user of another organisation' do
      access_token = user_token(alice)

      expect { create_plan(token: access_token, contact: { name: 'Ben', mbox: ben.email }) }
        .not_to(change { everything_counted })
      expect(response).to have_http_status(:bad_request)
      expect(Role.where(user_id: ben.id)).to be_empty
    end

    it 'refuses a contact without an account, such as a mistyped email address' do
      access_token = user_token(alice)

      expect { create_plan(token: access_token, contact: { name: 'Carol', mbox: 'carol@institute-a.exampel' }) }
        .not_to(change { everything_counted })
      expect(response).to have_http_status(:bad_request)
      expect(response.body).to include('must be an active user of your organisation')
    end

    it "doesn't use an ORCID iD in the contact to pick an account" do
      access_token = user_token(alice)

      expect do
        create_plan(token: access_token,
                    contact: { name: 'Someone', mbox: 'someone@example.org',
                               contact_id: { type: 'orcid', identifier: ben_orcid.value } })
      end.not_to(change { everything_counted })
      expect(response).to have_http_status(:bad_request)
      expect(Role.where(user_id: ben.id)).to be_empty
    end

    it 'can read back the plan it created for itself' do
      access_token = user_token(alice)
      create_plan(token: access_token, contact: { name: 'Alice', mbox: alice.email })
      get "/api/v1/plans/#{created_plan.id}",
          headers: json_headers.merge('Authorization' => "Bearer #{access_token}")

      expect(response).to have_http_status(:ok)
    end

    it "doesn't change the identity of an existing user named as contact" do
      access_token = user_token(alice)

      # With an affiliation: the old code then invited the contact and
      # copied the submitted ORCID iD onto the existing account
      expect do
        create_plan(token: access_token,
                    contact: { name: 'Carol', mbox: carol.email, affiliation: { name: org_a.name },
                               contact_id: { type: 'orcid', identifier: '0000-0000-0000-0001' } })
      end.not_to(change { carol.reload.identifiers.map(&:value).sort })
      expect(response).to have_http_status(:created)
      expect(creators(created_plan)).to eq([carol])
    end
  end

  context 'when an API client creates a plan' do
    let!(:dave) { create(:user, email: 'dave@institute-a.example') }
    let(:client) { create(:api_client, org: org_a, contact_name: 'Dave', contact_email: dave.email) }

    it 'makes the contact the owner and the API client contact co-owner and principal investigator' do
      create_plan(token: client_token(client), contact: { name: 'Carol', mbox: carol.email })

      expect(response).to have_http_status(:created)
      expect(creators(created_plan)).to eq([carol])
      expect(co_owners(created_plan)).to eq([dave])
      expect(created_plan.api_client_id).to eq(client.id)
      expect(response_dmp.dig('contact', 'mbox')).to eq(carol.email)
      expect(investigators).to eq([dave.email])
    end

    it 'lists an API client contact without an account as principal investigator only' do
      no_account = create(:api_client, org: org_a, contact_name: 'Erin', contact_email: 'erin@institute-a.example')

      create_plan(token: client_token(no_account), contact: { name: 'Carol', mbox: carol.email })

      expect(response).to have_http_status(:created)
      expect(created_plan.roles.map(&:user)).to eq([carol])
      expect(investigators).to eq(['erin@institute-a.example'])
    end

    it "doesn't make an API client contact from another organisation co-owner" do
      other_org_contact = create(:api_client, org: org_a, contact_name: 'Ben', contact_email: ben.email)

      create_plan(token: client_token(other_org_contact), contact: { name: 'Carol', mbox: carol.email })

      expect(response).to have_http_status(:created)
      expect(created_plan.roles.map(&:user)).to eq([carol])
    end

    it 'lets the API client contact make a plan of their own' do
      create_plan(token: client_token(client), contact: { name: 'Dave', mbox: dave.email })

      expect(response).to have_http_status(:created)
      expect(created_plan.roles.map(&:user)).to eq([dave])
      expect(creators(created_plan)).to eq([dave])
      expect(investigators).to be_empty
    end

    it 'refuses a contact who is a user of another organisation' do
      access_token = client_token(client)

      expect { create_plan(token: access_token, contact: { name: 'Ben', mbox: ben.email }) }
        .not_to(change { everything_counted })
      expect(response).to have_http_status(:bad_request)
    end

    it "refuses a contact without an account and doesn't invite them" do
      access_token = client_token(client)

      expect { create_plan(token: access_token, contact: { name: 'New', mbox: 'new@institute-a.example' }) }
        .not_to(change { everything_counted })
      expect(response).to have_http_status(:bad_request)
    end

    it 'refuses when neither contact is a user of its organisation' do
      access_token = client_token(create(:api_client, org: org_a, contact_email: 'erin@institute-a.example'))

      expect { create_plan(token: access_token, contact: { name: 'New', mbox: 'new@institute-a.example' }) }
        .not_to(change { everything_counted })
      expect(response).to have_http_status(:bad_request)
    end

    it 'refuses when the API client has no organisation' do
      access_token = client_token(create(:api_client, org: nil, contact_email: dave.email))

      expect { create_plan(token: access_token, contact: { name: 'Carol', mbox: carol.email }) }
        .not_to(change { everything_counted })
      expect(response).to have_http_status(:bad_request)
    end

    it 'never gives the plan to the user whose ID happens to equal the API client ID' do
      same_id_client = create(:api_client, id: ben.id, org: org_a)

      create_plan(token: client_token(same_id_client), contact: { name: 'Carol', mbox: carol.email })

      expect(response).to have_http_status(:created)
      expect(Role.where(user_id: ben.id)).to be_empty
    end
  end
end
