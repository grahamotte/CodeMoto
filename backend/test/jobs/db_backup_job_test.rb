require "test_helper"
require "tmpdir"

class DbBackupJobTest < ActiveSupport::TestCase
  Status = Data.define(:successful, :exitstatus) do
    def success? = successful
  end

  def setup
    @backup_directory = Dir.mktmpdir("db-backup-job-test")
    ENV["BACKUP_ACCESS_KEY_ID"] = "test_access_key"
    ENV["BACKUP_SECRET_ACCESS_KEY"] = "test_secret_key"
    ENV["BACKUP_LOCAL_DIR"] = @backup_directory
    ENV["BACKUP_ENDPOINT"] = "https://s3.example.com"
    ENV["BACKUP_BUCKET"] = "test-bucket"
  end

  def teardown
    FileUtils.remove_entry(@backup_directory)
    %w[
      BACKUP_ACCESS_KEY_ID
      BACKUP_SECRET_ACCESS_KEY
      BACKUP_LOCAL_DIR
      BACKUP_ENDPOINT
      BACKUP_BUCKET
    ].each { |key| ENV.delete(key) }
  end

  def test_backup_directory_defaults_to_the_home_directory
    ENV.delete("BACKUP_LOCAL_DIR")

    assert_equal File.join(Dir.home, "backups"), DbBackupJob.new.send(:backup_directory)
  end

  def test_perform_uploads_backups_with_write_only_commands
    job, commands = build_job do |_, command|
      if command.first == "/usr/bin/pg_dump"
        File.binwrite(command.fetch(command.index("--file") + 1), "database dump")
      end

      [ "", "", success ]
    end

    job.perform

    dump = commands.find { |_, command| command.first == "/usr/bin/pg_dump" }.last
    storage_commands = commands.select { |_, command| command.first == "aws" }
    assert_equal 1, storage_commands.length
    upload = storage_commands.first.last
    key = File.basename(upload.fetch(-2))
    assert_equal [ "--clean", "--file" ], dump.slice(1, 2)
    assert_equal [ "s3", "cp" ], upload.slice(3, 2)
    assert_equal [ "#{@backup_directory}/#{key}", "s3://test-bucket/#{key}" ], upload.last(2)
    assert_empty Dir.children(@backup_directory)

    storage_environment = storage_commands.first.first
    assert_equal "test_access_key", storage_environment.fetch("AWS_ACCESS_KEY_ID")
    assert_equal "test_secret_key", storage_environment.fetch("AWS_SECRET_ACCESS_KEY")
    assert_equal "standard", storage_environment.fetch("AWS_RETRY_MODE")
    assert_equal "6", storage_environment.fetch("AWS_MAX_ATTEMPTS")
    refute commands.flat_map { |_, command| command }.include?("test_secret_key")
  end

  def test_upload_failure_retains_dump_and_stops_remote_work
    job, commands = build_job do |_, command|
      if command.first == "/usr/bin/pg_dump"
        File.binwrite(command.fetch(command.index("--file") + 1), "recoverable dump")
        next [ "", "", success ]
      end
      next [ "", "connection closed during part 41", failure ] if command.each_cons(2).any? { |items| items == [ "s3", "cp" ] }

      [ "", "", success ]
    end

    error = assert_raises(DbBackupJob::BackupError) { job.perform }

    assert_includes error.message, "connection closed during part 41"
    assert_equal 1, completed_dumps.length
    assert_equal "recoverable dump", File.binread(completed_dumps.first)
    assert_equal 1, commands.count { |_, command| command.first == "aws" }
  end

  def test_retry_reuses_retained_dump
    upload_attempts = 0
    dump_attempts = 0
    job, = build_job do |_, command|
      if command.first == "/usr/bin/pg_dump"
        dump_attempts += 1
        File.binwrite(command.fetch(command.index("--file") + 1), "recoverable dump")
      end
      if command.each_cons(2).any? { |items| items == [ "s3", "cp" ] }
        upload_attempts += 1
        next [ "", "connection closed", failure ] if upload_attempts == 1
      end

      [ "", "", success ]
    end

    assert_raises(DbBackupJob::BackupError) { job.perform }
    job.perform

    assert_equal 1, dump_attempts
    assert_equal 2, upload_attempts
    assert_empty completed_dumps
  end

  def test_dump_failure_does_not_upload
    job, commands = build_job do |_, command|
      next [ "", "pg_dump failed", failure ] if command.first == "/usr/bin/pg_dump"

      [ "", "", success ]
    end

    error = assert_raises(DbBackupJob::BackupError) { job.perform }

    assert_includes error.message, "pg_dump failed"
    refute commands.any? { |_, command| command.first == "aws" }
    assert_empty completed_dumps
  end

  def test_new_scheduled_execution_preserves_a_new_dump_during_an_outage
    pending_path = File.join(@backup_directory, "#{db_name}_previous-job_#{1.day.ago.to_i}.sql")
    File.binwrite(pending_path, "previous dump")
    job, = build_job do |_, command|
      if command.first == "/usr/bin/pg_dump"
        File.binwrite(command.fetch(command.index("--file") + 1), "current dump")
        next [ "", "", success ]
      end
      next [ "", "storage unavailable", failure ] if command.each_cons(2).any? { |items| items == [ "s3", "cp" ] }

      [ "", "", success ]
    end

    assert_raises(DbBackupJob::BackupError) { job.perform }

    assert_equal [ "current dump", "previous dump" ], completed_dumps.map { |path| File.binread(path) }.sort
  end

  private

  def db_name = ActiveRecord::Base.connection_db_config.database

  def build_job(&response)
    commands = []
    job = DbBackupJob.new
    job.define_singleton_method(:capture) do |environment, command|
      commands << [ environment, command ]
      response.call(environment, command)
    end
    [ job, commands ]
  end

  def completed_dumps
    Dir[File.join(@backup_directory, "*.sql")]
  end

  def success = Status.new(successful: true, exitstatus: 0)
  def failure = Status.new(successful: false, exitstatus: 1)
end
