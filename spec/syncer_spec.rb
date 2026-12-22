# frozen_string_literal: true

require 'spec_helper'
require 'syncer'
require 'tmpdir'

RSpec.describe Syncer do
  describe '#initialize' do
    it 'creates a new syncer instance with valid config' do
      config = {
        database_path: 'tmp/test_conversations.db',
        log_file: 'tmp/test.log',
        log_level: 'ERROR',
        redmine_url: 'https://redmine.example.com',
        redmine_human_api_key: 'human-key',
        redmine_claude_api_key: 'claude-key',
        redmine_project_id: 'test-project',
        redmine_human_user_id: 1,
        redmine_claude_user_id: 2,
        redmine_tracker_id: 1,
        redmine_status_id: 1,
        redmine_priority_id: 2
      }

      syncer = described_class.new(config)
      expect(syncer).to be_a(Syncer)
    end
  end

  describe 'closed status ID' do
    def close_status_for(value)
      redmine = instance_double(RedmineClient, create_issue: { 'id' => 20 }, process_messages: nil)
      status = nil
      allow(redmine).to receive(:close_issue) { |_id, _note, status_id| status = status_id }
      allow(RedmineClient).to receive(:new).and_return(redmine)

      Dir.mktmpdir do |dir|
        syncer = described_class.new(
          database_path: File.join(dir, 'db.sqlite'), log_file: File.join(dir, 'sync.log'), log_level: 'ERROR',
          redmine_url: 'https://redmine.example.com', redmine_closed_status_id: value
        )
        syncer.db.create_conversation('conv-1', 10, 'm0', described_class::CONTENT_VERSION - 1)
        syncer.import(instance_double(ClaudeExportProcessor, process: [{ id: 'conv-1', messages: [{ id: 'm1' }] }]))
      end

      status
    end

    it 'closes a superseded issue with status 5 when the ID is unset or empty' do
      expect(close_status_for(nil)).to eq(5)
      expect(close_status_for('')).to eq(5)
    end

    it 'closes a superseded issue with the given status ID' do
      expect(close_status_for('6')).to eq(6)
    end

    it 'raises an error naming the setting for a non-numeric ID' do
      expect do
        described_class.new(
          database_path: 'tmp/test_conversations.db',
          log_file: 'tmp/test.log',
          redmine_url: 'https://redmine.example.com',
          redmine_closed_status_id: 'closed'
        )
      end.to raise_error(RedmineClient::InvalidIdError, 'REDMINE_CLOSED_STATUS_ID must be an integer, got "closed"')
    end
  end

  describe 'importing new messages of an already imported conversation' do
    def posted_after(messages, last_id)
      redmine = instance_double(RedmineClient)
      posted = []
      allow(redmine).to receive(:process_messages) { |_issue_id, new_messages| posted.concat(new_messages) }
      allow(RedmineClient).to receive(:new).and_return(redmine)

      Dir.mktmpdir do |dir|
        syncer = described_class.new(
          database_path: File.join(dir, 'db.sqlite'), log_file: File.join(dir, 'sync.log'), log_level: 'ERROR',
          redmine_url: 'https://redmine.example.com'
        )
        syncer.db.create_conversation('conv-1', 10, last_id, described_class::CONTENT_VERSION)
        syncer.import(instance_double(ClaudeExportProcessor, process: [{ id: 'conv-1', messages: messages }]))
        expect(File.read(File.join(dir, 'sync.log'))).not_to include('Failed to process conversation')
      end

      posted
    end

    let(:messages) { [{ id: 'a' }, { id: 'b' }, { id: 'c' }] }

    it 'posts the messages after the last processed one by position' do
      expect(posted_after(messages, 'a')).to eq([{ id: 'b' }, { id: 'c' }])
    end

    it 'posts nothing when the last message is the most recent' do
      expect(posted_after(messages, 'c')).to eq([])
    end

    it 'posts all messages when there is no last processed id' do
      expect(posted_after(messages, nil)).to eq(messages)
    end

    it 'posts nothing (no duplicates) when the last id is not found' do
      expect(posted_after(messages, 'missing')).to eq([])
    end

    it 'works regardless of id ordering (random UUIDs)' do
      shuffled = [{ id: 'zzz' }, { id: 'aaa' }, { id: 'mmm' }]
      expect(posted_after(shuffled, 'zzz')).to eq([{ id: 'aaa' }, { id: 'mmm' }])
    end
  end

  describe '#apply_tags' do
    let(:syncer) do
      described_class.new(
        database_path: 'tmp/test_conversations.db', log_file: 'tmp/test.log', log_level: 'ERROR',
        redmine_url: 'https://redmine.example.com', redmine_human_api_key: 'h',
        redmine_claude_api_key: 'c', redmine_project_id: 'p',
        redmine_human_user_id: 1, redmine_claude_user_id: 2
      )
    end

    let(:db) { syncer.instance_variable_get(:@db) }
    let(:redmine) { syncer.instance_variable_get(:@redmine) }
    let(:conversation) { { id: 'conv-1', tags: %w[claude web] } }

    it 'always sets tags on a fresh issue, ignoring stale tags_applied' do
      allow(db).to receive(:get_applied_tags).and_return(%w[claude web]) # stale (e.g. after supersede)
      allow(db).to receive(:set_applied_tags)
      expect(redmine).to receive(:set_tags).with(99, %w[claude web]).and_return(%w[claude web])

      syncer.send(:apply_tags, 99, conversation, fresh: true)
    end

    it 'skips an existing issue whose tags are already applied' do
      allow(db).to receive(:get_applied_tags).and_return(%w[claude web])
      expect(redmine).not_to receive(:add_tags)
      expect(redmine).not_to receive(:set_tags)

      syncer.send(:apply_tags, 99, conversation, fresh: false)
    end

    it 'additively tags an existing issue that is missing tags' do
      allow(db).to receive(:get_applied_tags).and_return([])
      allow(db).to receive(:set_applied_tags)
      expect(redmine).to receive(:add_tags).with(99, %w[claude web]).and_return(%w[claude web])

      syncer.send(:apply_tags, 99, conversation, fresh: false)
    end
  end

  describe '#sync_source_archive' do
    let(:syncer) do
      described_class.new(
        database_path: 'tmp/test_conversations.db', log_file: 'tmp/test.log', log_level: 'ERROR',
        redmine_url: 'https://redmine.example.com', redmine_human_api_key: 'h',
        redmine_claude_api_key: 'c', redmine_project_id: 'p',
        redmine_human_user_id: 1, redmine_claude_user_id: 2
      )
    end

    let(:redmine) { syncer.instance_variable_get(:@redmine) }
    let(:conversation) do
      { id: 'conv-1', source_files: { 'conversation.json' => '{"uuid":"conv-1"}' }, messages: [{ id: 'm1' }] }
    end

    it 'uploads a snapshot once per distinct source and again when the source changes' do
      uploaded = []
      allow(redmine).to receive(:add_attachments) { |_issue, atts, user, _header| uploaded << [atts.first, user] }

      syncer.send(:sync_source_archive, 99, conversation)
      syncer.send(:sync_source_archive, 99, conversation)
      changed = conversation.merge(source_files: { 'conversation.json' => '{"uuid":"conv-1","more":1}' })
      syncer.send(:sync_source_archive, 99, changed)

      expect(uploaded.size).to eq(2)
      expect(uploaded.map { |att, _| att[:content_type] }).to eq(%w[application/zip application/zip])
      expect(uploaded.map(&:last)).to eq([1, 1])
      expect(uploaded.map { |att, _| att[:key] }.uniq.size).to eq(2)
    end

    it 'skips conversations without source files' do
      expect(redmine).not_to receive(:add_attachments)
      syncer.send(:sync_source_archive, 99, conversation.merge(source_files: nil))
    end

    it 'does not raise or record the snapshot when the upload fails' do
      allow(redmine).to receive(:add_attachments).and_raise('413 Request Entity Too Large')

      expect { syncer.send(:sync_source_archive, 99, conversation) }.not_to raise_error
      expect(syncer.db.attachment_kind_synced?('conv-1', 'source')).to be false
    end
  end

  describe '#ordered_by_creation' do
    let(:syncer) do
      described_class.new(
        database_path: 'tmp/test_conversations.db', log_file: 'tmp/test.log', log_level: 'ERROR',
        redmine_url: 'https://redmine.example.com', redmine_human_api_key: 'h',
        redmine_claude_api_key: 'c', redmine_project_id: 'p',
        redmine_human_user_id: 1, redmine_claude_user_id: 2
      )
    end

    it 'sorts items oldest-first by created_at' do
      items = [
        { id: 'new', created_at: Time.new(2026, 3, 1) },
        { id: 'old', created_at: Time.new(2024, 1, 1) },
        { id: 'mid', created_at: Time.new(2025, 6, 1) }
      ]
      expect(syncer.send(:ordered_by_creation, items).map { |i| i[:id] }).to eq(%w[old mid new])
    end
  end
end
