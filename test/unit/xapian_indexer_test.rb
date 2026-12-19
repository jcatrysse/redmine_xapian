# frozen_string_literal: true

# Redmine Xapian is a Redmine plugin to allow attachments searches by content.
#
# Xabier Elkano, Karel Pičman <karel.picman@kontron.com>
#
# This file is part of Redmine Xapian plugin.
#
# Redmine Xapian plugin is free software: you can redistribute it and/or modify it under the terms of the GNU General
# Public License as published by the Free Software Foundation, either version 3 of the License, or (at your option) any
# later version.
#
# Redmine Xapian plugin is distributed in the hope that it will be useful, but WITHOUT ANY WARRANTY; without even
# the implied warranty of MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the GNU General Public License for
# more details.
#
# You should have received a copy of the GNU General Public License along with Redmine Xapian plugin. If not, see
# <https://www.gnu.org/licenses/>.

# extra/xapian_indexer.rb is a script that loads Redmine and starts indexing as soon as it is required, so this test
# does not load it. It takes the source of convert_to_text from the script and evaluates it in a module whose handler
# constants point to a stub script; the OCR tests take ocr_filters the same way. It needs no Redmine and runs on its
# own: ruby test/unit/xapian_indexer_test.rb

require 'minitest/autorun'
require 'shellwords'
require 'fileutils'
require 'open3'
require 'pty'
require 'tmpdir'

# Indexer text conversion test
class XapianIndexerTest < Minitest::Test
  INDEXER = File.expand_path('../../extra/xapian_indexer.rb', __dir__)
  UNZIP_BIN = ['/usr/bin/unzip', '/usr/local/bin/unzip'].find { |f| File.executable?(f) }
  ZIP_BIN = ['/usr/bin/zip', '/usr/local/bin/zip'].find { |f| File.executable?(f) }
  CONVERT_BIN = ['/usr/bin/convert', '/usr/local/bin/convert'].find { |f| File.executable?(f) }
  OMINDEX_BIN = ['/usr/bin/omindex', '/usr/local/bin/omindex'].find { |f| File.executable?(f) }
  VIPS_BIN = ['/usr/bin/vips', '/usr/local/bin/vips'].find { |f| File.executable?(f) }
  OCR_TOOLS = %w[tesseract convert identify].all? { |t| system('which', t, out: File::NULL, err: File::NULL) }

  def setup
    @dir = Dir.mktmpdir('xapian_indexer_test')
    @stub = File.join(@dir, 'stub_handler')
    File.write @stub, <<~SH
      #!/bin/sh
      # Prints the arguments it got, then the content of the file given after the options
      echo "args: $*"
      cat "$2"
    SH
    File.chmod 0o755, @stub
    @indexer = Module.new
    @indexer.const_set :FORMAT_HANDLERS, {
      'pdf' => "#{@stub.shellescape} --opt",
      'doc' => "#{@stub.shellescape} --opt",
      'docx' => "#{UNZIP_BIN} -o"
    }
    @indexer.const_set :UNZIP, "#{UNZIP_BIN} -o"
    src = File.read(INDEXER, encoding: 'UTF-8')
    %w[my_log convert_to_text].each do |name|
      start = src.index(/^def #{name}\b/)
      @indexer.module_eval src[start..][/\A.*?^end\n/m], INDEXER, src[0, start].count("\n") + 1
    end
    @indexer.send :module_function, :convert_to_text, :my_log
  end

  def teardown
    FileUtils.rm_rf @dir
  end

  def convert(name, content, type)
    fpath = File.join(@dir, name)
    File.binwrite fpath, content
    Dir.chdir(@dir) { @indexer.convert_to_text(fpath, type) }
  end

  def assert_nothing_ran
    assert_empty Dir.glob(File.join(@dir, 'pwned*')), 'a file name was run as a shell command'
  end

  def test_pdf_name_with_shell_metacharacters_is_data
    name = 'a;touch${IFS}pwned;.pdf'
    text = convert(name, 'pdf body', 'pdf')
    assert_nothing_ran
    assert_equal "args: --opt #{@dir}/#{name} -\npdf body", text
  end

  def test_other_name_with_shell_metacharacters_is_data
    name = 'b`touch pwned1`$(touch pwned2).doc'
    text = convert(name, 'doc body', 'doc')
    assert_nothing_ran
    assert_equal "args: --opt #{@dir}/#{name}\ndoc body", text
  end

  def test_docx_name_with_shell_metacharacters_is_data
    skip 'unzip or zip not installed' unless UNZIP_BIN && ZIP_BIN

    src = File.join(@dir, 'src')
    FileUtils.mkdir_p File.join(src, 'word')
    File.write File.join(src, 'word', 'document.xml'), '<w:p>docx body</w:p>'
    system ZIP_BIN, '-qr', File.join(@dir, 'doc.zip'), 'word', chdir: src, exception: true
    [
      'c"$(touch${IFS}pwned1)".docx',
      'c`touch${IFS}pwned2`.docx',
      'c;touch${IFS}pwned3;.docx'
    ].each do |name|
      text = convert(name, File.binread(File.join(@dir, 'doc.zip')), 'docx')
      assert_nothing_ran
      assert_equal "<w:p>docx body</w:p>\n", text
    end
  end

  def test_ods_is_not_extracted_into_the_working_dir
    skip 'unzip or zip not installed' unless UNZIP_BIN && ZIP_BIN

    @indexer.const_get(:FORMAT_HANDLERS)['ods'] = "#{UNZIP_BIN} -o"
    src = File.join(@dir, 'src')
    FileUtils.mkdir_p src
    File.write File.join(src, 'content.xml'), '<text:p>ods body</text:p>'
    File.write File.join(src, 'extra.rb'), 'not to be extracted here'
    system ZIP_BIN, '-q', File.join(@dir, 'ods.zip'), 'content.xml', 'extra.rb', chdir: src, exception: true
    text = convert('sheet.ods', File.binread(File.join(@dir, 'ods.zip')), 'ods')
    assert_equal "<text:p>ods body</text:p>\n", text
    refute_path_exists File.join(@dir, 'extra.rb'), 'archive extracted into the working directory'
  end

  def zip_archive(name, files, symlinks = {})
    src = File.join(@dir, "src_#{name}")
    files.merge(symlinks).each_key { |path| FileUtils.mkdir_p File.dirname(File.join(src, path)) }
    files.each { |path, content| File.write File.join(src, path), content }
    symlinks.each { |path, target| File.symlink target, File.join(src, path) }
    zip = File.join(@dir, "#{name}.zip")
    system ZIP_BIN, '-q', '--symlinks', zip, *files.keys, *symlinks.keys, chdir: src, exception: true
    File.binread zip
  end

  def test_symlinked_member_is_not_followed
    skip 'unzip or zip not installed' unless UNZIP_BIN && ZIP_BIN

    marker = File.join(@dir, 'marker.txt')
    File.write marker, 'MARKER_OUTSIDE_THE_ARCHIVE'
    text = convert('link.docx', zip_archive('link', { 'other.xml' => 'x' }, { 'word/document.xml' => marker }), 'docx')
    assert_nil text.index('MARKER_OUTSIDE_THE_ARCHIVE'), 'a symbolic link in the archive was followed'
  end

  def test_archive_members_still_convert
    skip 'unzip or zip not installed' unless UNZIP_BIN && ZIP_BIN

    %w[odt pptx].each { |t| @indexer.const_get(:FORMAT_HANDLERS)[t] = "#{UNZIP_BIN} -o" }
    docx = zip_archive('docx', { 'word/document.xml' => '<w:p>docx body</w:p>', 'word/styles.xml' => 'no' })
    assert_equal "<w:p>docx body</w:p>\n", convert('a.docx', docx, 'docx')
    odt = zip_archive('odt', { 'content.xml' => '<text:p>odt body</text:p>', 'styles.xml' => 'no' })
    assert_equal "<text:p>odt body</text:p>\n", convert('a.odt', odt, 'odt')
    pptx = zip_archive('pptx', { 'ppt/slides/slide2.xml' => '<a:t>two</a:t>',
                                 'ppt/slides/slide1.xml' => '<a:t>one</a:t>',
                                 'ppt/slides/s[1].xml' => '<a:t>three</a:t>', 'ppt/slides/s1.xml' => '<a:t>four</a:t>',
                                 'ppt/slides/_rels/slide1.xml.rels' => 'no', 'ppt/presentation.xml' => 'no' })
    assert_equal "<a:t>four</a:t>\n<a:t>three</a:t>\n<a:t>one</a:t>\n<a:t>two</a:t>\n", convert('a.pptx', pptx, 'pptx')
  end

  def test_broken_archive_leaves_nothing_for_the_next_file
    skip 'unzip or zip not installed' unless UNZIP_BIN && ZIP_BIN

    @indexer.const_get(:FORMAT_HANDLERS)['pptx'] = "#{UNZIP_BIN} -o"
    broken = zip_archive('broken', { 'ppt/slides/slide9.xml' => '<a:t>stale</a:t>' })
    assert_equal '', convert('broken.docx', broken, 'docx')
    pptx = zip_archive('pptx', { 'ppt/slides/slide1.xml' => '<a:t>one</a:t>' })
    assert_equal "<a:t>one</a:t>\n", convert('a.pptx', pptx, 'pptx')
  end

  def test_archive_with_unzip_warning_still_converts
    skip 'unzip or zip not installed' unless UNZIP_BIN && ZIP_BIN

    docx = zip_archive('prefixed', { 'word/document.xml' => '<w:p>docx body</w:p>' })
    assert_equal "<w:p>docx body</w:p>\n", convert('prefixed.docx', "PREFIXED#{docx}", 'docx')
    assert_equal '', convert('missing.docx', zip_archive('missing', { 'other.xml' => 'x' }), 'docx')
  end

  def test_type_without_handler_does_not_raise
    assert_equal '', convert('slides.ppt', 'ppt body', 'ppt,pps')
    assert_equal '', convert('x.unknown', 'body', nil)
  end

  def test_powerpoint_mime_type_has_a_handler
    src = File.read(INDEXER, encoding: 'UTF-8')
    mime = Module.new
    mime.module_eval src[/^MIME_TYPES = \{.*?^\}\.freeze\n/m]
    mime.module_eval src[/^FORMAT_HANDLERS = \{.*?^\}\.freeze\n/m].gsub(/=> [A-Z]+\b/, "=> 'handler'")
    mime::MIME_TYPES.each_value do |type|
      next if type == 'js'

      assert mime::FORMAT_HANDLERS.key?(type), "no handler for #{type}"
    end
  end

  def test_plain_names_still_convert
    assert_equal "args: --opt #{@dir}/report.pdf -\npdf body", convert('report.pdf', 'pdf body', 'pdf')
    assert_equal "args: --opt #{@dir}/old.doc\ndoc body", convert('old.doc', 'doc body', 'doc')
  end

  # The indexer's OCR constants and ocr_filters, evaluated in a module
  def ocr_filter
    src = File.read(INDEXER, encoding: 'UTF-8')
    filter = Module.new
    start = src.index(/^OCR_SCRIPT = /)
    filter.module_eval src[start..][/\A.*?(?=^# Directory containing)/m], INDEXER, src[0, start].count("\n") + 1
    start = src.index(/^def ocr_filters\b/)
    filter.module_eval src[start..][/\A.*?^end\n/m], INDEXER, src[0, start].count("\n") + 1
    filter.send :module_function, :ocr_filters
    filter
  end

  # Runs the indexer's OCR filter on an image the way omindex does: through sh, %f as a quoted path. What it writes to
  # stderr is kept in @ocr_errors.
  def ocr(image, env = {}, strategy: 'all', max_side: 2560, time_limit: nil, verbose: false)
    command = ocr_filter.ocr_filters(strategy, max_side, time_limit, verbose).first.delete_prefix('--filter=image/png:')
    quoted = "'#{image.gsub("'") { "'\\''" }}'"
    errors = File.join(@dir, 'ocr_errors')
    text = IO.popen(env, ['sh', '-c', command.gsub('%f') { quoted }], err: errors, &:read)
    @ocr_errors = File.read(errors)
    text
  end

  # Puts a tesseract in front of the PATH that logs each call and prints a fixed text; with an output base and the tsv
  # config, it writes the text and words.tsv there instead. It fails while the file "fail" exists, removes the cache
  # directory while the file "vanish" exists, as the indexer does when it ends, and sleeps on an image named slow and,
  # while the file "slow_stdin" exists, on an image from stdin
  def fake_tesseract
    FileUtils.mkdir_p File.join(@dir, 'bin')
    File.write File.join(@dir, 'bin', 'tesseract'), <<~SH
      #!/bin/sh
      [ "$1" = stdin ] && cat > /dev/null
      echo "$*" >> #{File.join(@dir, 'tesseract.log')}
      [ -f #{File.join(@dir, 'vanish')} ] && rm -rf #{File.join(@dir, 'cache')}
      [ -f #{File.join(@dir, 'fail')} ] && exit 1
      case "$1" in *slow*) echo $$ >> #{File.join(@dir, 'slow.pids')}; exec sleep 20 ;; esac
      [ "$1" = stdin ] && [ -f #{File.join(@dir, 'slow_stdin')} ] && echo $$ >> #{File.join(@dir, 'slow.pids')} &&
        exec sleep 20
      [ -f #{File.join(@dir, 'pause')} ] && sleep 1 && [ "$1" != stdin ] && sleep 1
      text="ocrtext pass"
      [ -f #{File.join(@dir, 'named')} ] && text="ocrtext $*"
      if [ "$2" = - ]; then
        echo "$text"
      else
        echo "$text" > "$2.txt"
        printf 'level\tpage_num\tblock_num\tpar_num\tline_num\tword_num\tleft\ttop\twidth\theight\tconf\ttext\n' > "$2.tsv"
        cat #{File.join(@dir, 'words.tsv')} >> "$2.tsv" 2>/dev/null
      fi
      exit 0
    SH
    File.chmod 0o755, File.join(@dir, 'bin', 'tesseract')
    { 'PATH' => "#{@dir}/bin:#{ENV.fetch('PATH', nil)}" }
  end

  # The pids of the fake tesseracts that slept, of which none may still run
  def slow_pids
    File.exist?(File.join(@dir, 'slow.pids')) ? File.readlines(File.join(@dir, 'slow.pids')).map(&:to_i) : []
  end

  def running?(pid)
    Process.kill 0, pid
    true
  rescue Errno::ESRCH
    false
  end

  # The words the fake tesseract reports in its tsv output, each with its confidence
  def words_found(words)
    rows = words.map { |word, conf| "5\t1\t1\t1\t1\t1\t0\t0\t9\t9\t#{conf}\t#{word}\n" }
    File.write File.join(@dir, 'words.tsv'), rows.join
  end

  def tesseract_log
    File.exist?(File.join(@dir, 'tesseract.log')) ? File.readlines(File.join(@dir, 'tesseract.log'), chomp: true) : []
  end

  def tesseract_calls
    tesseract_log.size
  end

  def clock
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end

  # Puts a convert in front of the PATH that logs each call and runs ImageMagick's
  def logging_convert
    FileUtils.mkdir_p File.join(@dir, 'bin')
    File.write File.join(@dir, 'bin', 'convert'), <<~SH
      #!/bin/sh
      echo "$*" >> #{File.join(@dir, 'convert.log')}
      exec #{CONVERT_BIN} "$@"
    SH
    File.chmod 0o755, File.join(@dir, 'bin', 'convert')
    { 'PATH' => "#{@dir}/bin:#{ENV.fetch('PATH', nil)}" }
  end

  def convert_log
    File.exist?(File.join(@dir, 'convert.log')) ? File.readlines(File.join(@dir, 'convert.log'), chomp: true) : []
  end

  # Gives env a PATH with every command of today's PATH but vips, so that the script takes ImageMagick's median
  def without_vips(env)
    novips = File.join(@dir, 'novips')
    FileUtils.mkdir_p novips
    ENV.fetch('PATH', '').split(':').each do |dir|
      Dir.glob(File.join(dir, '*')).each do |command|
        link = File.join(novips, File.basename(command))
        File.symlink command, link unless File.basename(command) == 'vips' || File.symlink?(link)
      end
    end
    env.merge('PATH' => "#{@dir}/bin:#{novips}")
  end

  def blank_image(name, size)
    path = File.join(@dir, name)
    system CONVERT_BIN, '-size', size, 'xc:white', path, exception: true
    path
  end

  def test_ocr_reads_small_text_in_a_status_bar
    skip 'tesseract or imagemagick not installed' unless OCR_TOOLS

    text = ocr(File.expand_path('../fixtures/files/ocr_status_bar.png', __dir__)).downcase.split(/[^a-z]+/)
    %w[cannot modify configuration settings while scanning].each { |word| assert_includes text, word }
  end

  def test_ocr_enlarges_small_images_only
    skip 'imagemagick not installed' unless CONVERT_BIN

    env = without_vips(logging_convert)
    { 'small.png' => '1000x1000', 'large.png' => '2100x2000' }.each do |name, size|
      ocr blank_image(name, size), env
    end
    calls = convert_log
    assert_equal(1, calls.count { |c| c.include?('small.png[0] -colorspace Gray -resize 200%') })
    assert_equal(0, calls.count { |c| c.include?('large.png[0]') })
    assert_equal(2, calls.count { |c| c.include?('-median 3') })
  end

  def test_ocr_reads_an_image_once_per_run
    skip 'tesseract or imagemagick not installed' unless OCR_TOOLS

    image = File.expand_path('../fixtures/files/ocr_status_bar.png', __dir__)
    uncached = ocr(image)
    log = File.join(@dir, 'tesseract.log')
    File.write File.join(@dir, 'tesseract'), <<~SH
      #!/bin/sh
      echo "$*" >> #{log}
      exec #{`which tesseract`.strip} "$@"
    SH
    File.chmod 0o755, File.join(@dir, 'tesseract')
    cache = File.join(@dir, 'cache')
    FileUtils.mkdir_p cache
    env = { 'PATH' => "#{@dir}:#{ENV.fetch('PATH', nil)}", 'REDMINE_XAPIAN_OCR_CACHE' => cache }
    texts = %w[english french dutch].map { ocr(image, env) }
    assert_equal 3, File.readlines(log).size, 'the image was read more than once'
    texts.each { |text| assert_equal uncached, text }
    assert_equal 1, Dir.children(cache).size
  end

  def test_ocr_cache_is_keyed_on_the_content
    skip 'imagemagick not installed' unless CONVERT_BIN

    env = fake_tesseract.merge('REDMINE_XAPIAN_OCR_CACHE' => File.join(@dir, 'cache'))
    FileUtils.mkdir_p File.join(@dir, 'cache')
    a = File.join(@dir, 'a.png')
    system CONVERT_BIN, '-size', '20x20', 'xc:white', a, exception: true
    hostile = File.join(@dir, %q(it's $(touch pwned1)`touch pwned2`;touch pwned3;"x".png))
    FileUtils.cp a, hostile
    other = File.join(@dir, 'b.png')
    system CONVERT_BIN, '-size', '20x20', 'xc:black', other, exception: true
    [a, hostile, other, a, hostile, other].each { |image| assert_equal "ocrtext pass\n" * 3, ocr(image, env) }
    assert_nothing_ran
    assert_equal 6, tesseract_calls, 'two images, three passes each'
    assert_equal 2, Dir.children(File.join(@dir, 'cache')).size
  end

  def test_ocr_cache_keeps_complete_reads_only
    skip 'imagemagick not installed' unless CONVERT_BIN

    env = fake_tesseract.merge('REDMINE_XAPIAN_OCR_CACHE' => File.join(@dir, 'cache'))
    FileUtils.mkdir_p File.join(@dir, 'cache')
    image = File.join(@dir, 'image.png')
    system CONVERT_BIN, '-size', '20x20', 'xc:white', image, exception: true
    File.write File.join(@dir, 'fail'), ''
    2.times do
      assert_equal '', ocr(image, env)
      assert_equal 1, Process.last_status.exitstatus
    end
    assert_empty Dir.children(File.join(@dir, 'cache')), 'a failed read was kept'
    File.unlink File.join(@dir, 'fail')
    2.times { assert_equal "ocrtext pass\n" * 3, ocr(image, env) }
    assert_equal 9, tesseract_calls, 'read again after a failure, then once'
    File.write File.join(@dir, 'vanish'), ''
    FileUtils.rm_f Dir.glob(File.join(@dir, 'cache', '*'))
    assert_equal "ocrtext pass\n" * 3, ocr(image, env), 'the cache was removed while the image was read'
    assert_predicate Process.last_status, :success?
  end

  def test_ocr_cache_is_removed_when_the_run_ends
    src = File.read(INDEXER, encoding: 'UTF-8')
    start = src.index(/^def make_ocr_cache\b/)
    assert start, 'make_ocr_cache not found in the indexer'
    method = src[start..][/\A.*?^end\n/m]
    { 'exit 0' => 0, 'exit 1' => 1, "raise 'indexing failed'" => 1, "Process.kill('INT', $$); sleep 5" => nil,
      "Process.kill('TERM', $$); sleep 5" => nil }.each do |ending, status|
      script = "require 'fileutils'\nrequire 'tmpdir'\n#{method}dir = make_ocr_cache(ARGV[0])\n" \
               "File.write(File.join(dir, 'x'), 'text')\nputs dir\n$stdout.flush\n#{ending}\n"
      out = IO.popen([RbConfig.ruby, '-e', script, @dir], err: File::NULL, &:read)
      assert_equal status, Process.last_status.exitstatus, ending if status
      assert_match(/xapian_ocr/, out)
      refute_path_exists out.strip, "cache left behind after #{ending}"
    end
  end

  def test_omindex_reads_an_image_once_for_all_languages
    skip 'omindex or imagemagick not installed' unless OMINDEX_BIN && CONVERT_BIN

    files = File.join(@dir, 'files')
    FileUtils.mkdir_p files
    system CONVERT_BIN, '-size', '20x20', 'xc:white', File.join(files, 'a.png'), exception: true
    FileUtils.cp File.join(files, 'a.png'), File.join(files, "it's $(touch pwned1)`touch pwned2`;touch pwned3.png")
    system CONVERT_BIN, '-size', '20x20', 'xc:black', File.join(files, 'b.gif'), exception: true
    env = fake_tesseract.merge('REDMINE_XAPIAN_OCR_CACHE' => File.join(@dir, 'cache'))
    FileUtils.mkdir_p File.join(@dir, 'cache')
    %w[english french dutch].each do |lang|
      cmd = [OMINDEX_BIN, *ocr_filter.ocr_filters('all', 2560, nil, false)]
      cmd.push '-s', lang, '--db', File.join(@dir, lang), files, '--url', '/', '--depth-limit=0'
      system env, *cmd, out: File::NULL, chdir: @dir, exception: true
      assert_match(/number of documents = 3/, `xapian-delve #{File.join(@dir, lang).shellescape}`)
      assert_match(/\bocrtext\b/, `xapian-delve -a #{File.join(@dir, lang).shellescape}`)
    end
    assert_nothing_ran
    assert_equal 6, tesseract_calls, 'two images, three passes each, for three languages'
  end

  # Runs the indexer with the given options and -V, which ends it before Redmine is loaded
  def indexer_options(*options)
    out = IO.popen([RbConfig.ruby, INDEXER, *options, '-V'], err: %i[child out], &:read)
    [Process.last_status.exitstatus, out]
  end

  def test_ocr_options_are_parsed
    status, out = indexer_options('--ocr-strategy', 'gated', '--ocr-max-side', '2000', '--ocr-time-limit', '0')
    assert_equal 0, status, out
    assert_match(/\A\d+\.\d+\n\z/, out)
    assert_equal 0, indexer_options('--ocr-strategy', 'all').first
    %w[--ocr-strategy=fast --ocr-max-side=0 --ocr-max-side=big --ocr-time-limit=-1 --ocr-time-limit=1.5].each do |opt|
      status, out = indexer_options(opt)
      assert_equal 1, status, opt
      assert_includes out, "invalid argument: #{opt}"
    end
  end

  def test_ocr_filters_pass_the_strategy_to_the_script
    script = File.expand_path('../../extra/xapian_ocr.sh', __dir__)
    filters = ocr_filter.ocr_filters('gated', 2000, 30, true)
    assert_equal(%w[image/png image/jpeg image/tiff image/gif image/bmp],
                 filters.map { |f| f[/\A--filter=([^:]+):/, 1] })
    filters.each { |f| assert_includes f, ":o() { sh #{script.shellescape} -s gated -m 2000 -t 30 -v %f; }; h=$(" }
    assert_includes ocr_filter.ocr_filters('gated', 2560, nil, false).first, ' -s gated -m 2560 -t 60 %f; }'
    assert_includes ocr_filter.ocr_filters('all', 2560, nil, false).first, ' -s all -m 2560 -t 0 %f; }'
  end

  def test_gated_reads_again_only_after_confident_words
    skip 'imagemagick not installed' unless CONVERT_BIN

    env = without_vips(fake_tesseract.merge(logging_convert))
    small = blank_image('small.png', '1000x1000')
    large = blank_image('large.png', '2100x2000')
    [small, large].each do |image|
      assert_equal "ocrtext pass\n", ocr(image, env, strategy: 'gated')
      assert_predicate Process.last_status, :success?
    end
    assert_equal 2, tesseract_calls, 'nothing found, read once'
    assert_match(%r{\A#{Regexp.escape(small)} \S+/text txt tsv\z}, tesseract_log.first)
    words_found [%w[Serial 96.2]]
    assert_equal "ocrtext pass\n" * 3, ocr(small, env, strategy: 'gated')
    assert_equal ['stdin -', 'stdin - --psm 4'], tesseract_log.last(2).sort
    assert_equal "ocrtext pass\n" * 2, ocr(large, env, strategy: 'gated', max_side: 1500)
    assert_equal 'stdin -', tesseract_log.last
    assert_equal 7, tesseract_calls
    assert_equal ["#{small} -colorspace Gray -median 3 -depth 8 pgm:-",
                  "#{small}[0] -colorspace Gray -resize 200% -bordercolor white -border 10 -alpha off -depth 8 pgm:-",
                  "#{large} -resize 1500x1500> -colorspace Gray -median 3 -depth 8 pgm:-"].sort, convert_log.sort
  end

  # Text that only the de-noised copy of a screenshot gives, such as record numbers in a list, is not lost with gated
  def test_gated_reads_small_images_with_words_as_all_does
    skip 'tesseract or imagemagick not installed' unless OCR_TOOLS

    shot = synthetic_images.first
    assert_equal ocr(shot), ocr(shot, strategy: 'gated')
  end

  def test_gate_counts_only_confident_words
    skip 'imagemagick not installed' unless CONVERT_BIN

    env = fake_tesseract
    image = blank_image('small.png', '1000x1000')
    words_found [%w[Serial 59.9], %w[No 96], %w[--- 96], %w[4-7 96], %w[|i| 96], ['', 96], %w[4711 -1]]
    ocr image, env, strategy: 'gated'
    assert_equal 1, tesseract_calls, 'no confident word of three characters'
    words_found [%w[Serial 59.9], %w[(4711) 60]]
    ocr image, env, strategy: 'gated'
    assert_equal 4, tesseract_calls, 'one confident word of three characters'
  end

  def test_gated_failed_read_keeps_its_exit_status
    skip 'imagemagick not installed' unless CONVERT_BIN

    env = fake_tesseract.merge('REDMINE_XAPIAN_OCR_CACHE' => File.join(@dir, 'cache'),
                               'TMPDIR' => File.join(@dir, 'tmp'))
    FileUtils.mkdir_p [File.join(@dir, 'cache'), File.join(@dir, 'tmp')]
    image = blank_image('image.png', '20x20')
    File.write File.join(@dir, 'fail'), ''
    assert_equal '', ocr(image, env, strategy: 'gated')
    assert_equal 1, Process.last_status.exitstatus
    assert_empty Dir.children(File.join(@dir, 'cache')), 'a failed read was kept'
    assert_empty Dir.children(File.join(@dir, 'tmp')), 'temporary files left behind'
  end

  def test_time_limit_keeps_what_finished
    skip 'imagemagick not installed' unless CONVERT_BIN

    env = fake_tesseract
    slow = blank_image('slow.png', '20x20')
    started = clock
    assert_equal "ocrtext pass\n" * 2, ocr(slow, env, time_limit: 2, verbose: true), 'the passes beside the slow one'
    assert_predicate Process.last_status, :success?
    assert_includes @ocr_errors, "xapian_ocr.sh: time limit of 2 s reached, #{slow} not read completely"
    assert_equal 3, tesseract_calls
    image = blank_image('image.png', '20x20')
    words_found [%w[Serial 96]]
    File.write File.join(@dir, 'slow_stdin'), ''
    assert_equal "ocrtext pass\n", ocr(image, env, strategy: 'gated', time_limit: 2)
    assert_predicate Process.last_status, :success?
    assert_empty @ocr_errors, 'reported without -v'
    assert_operator clock - started, :<, 15, 'a pass ran on after the time limit'
    File.unlink File.join(@dir, 'slow_stdin')
    assert_equal "ocrtext pass\n" * 3, ocr(image, env, time_limit: 2)
  end

  def test_time_limit_stops_every_pass
    skip 'imagemagick not installed' unless CONVERT_BIN

    env = fake_tesseract
    File.write File.join(@dir, 'slow_stdin'), ''
    slow = blank_image('slow.png', '20x20')
    started = clock
    assert_equal '', ocr(slow, env, time_limit: 2)
    assert_predicate Process.last_status, :success?
    assert_operator clock - started, :<, 10, 'a pass ran on after the time limit'
    assert_equal 3, slow_pids.size, 'the passes did not run at the same time'
    assert_empty slow_pids.select { |pid| running?(pid) }, 'a pass still runs'
  end

  # The first read ends last here, and its text is still printed first
  def test_passes_run_at_the_same_time_and_print_in_order
    skip 'imagemagick not installed' unless CONVERT_BIN

    env = fake_tesseract
    FileUtils.touch [File.join(@dir, 'pause'), File.join(@dir, 'named')]
    image = blank_image('image.png', '20x20')
    started = clock
    assert_equal "ocrtext #{image} -\nocrtext stdin - --psm 4\nocrtext stdin -\n", ocr(image, env)
    assert_operator clock - started, :<, 3.5, 'the passes ran one after the other'
    words_found [%w[Serial 96]]
    assert_match %r{\Aocrtext #{Regexp.escape(image)} \S+/text txt tsv\nocrtext stdin - --psm 4\nocrtext stdin -\n\z},
                 ocr(image, env, strategy: 'gated')
  end

  # Puts a vips in front of the PATH that logs each call and runs the real one
  def logging_vips
    FileUtils.mkdir_p File.join(@dir, 'bin')
    File.write File.join(@dir, 'bin', 'vips'), <<~SH
      #!/bin/sh
      echo "$*" >> #{File.join(@dir, 'vips.log')}
      exec #{VIPS_BIN} "$@"
    SH
    File.chmod 0o755, File.join(@dir, 'bin', 'vips')
    { 'PATH' => "#{@dir}/bin:#{ENV.fetch('PATH', nil)}" }
  end

  # vips takes the median of the de-noised copy when it is installed, and Tesseract reads the same text as with
  # ImageMagick's; not of a copy with transparency, which vips does not keep
  def test_vips_takes_the_median_when_installed
    skip 'tesseract, imagemagick or vips not installed' unless OCR_TOOLS && VIPS_BIN

    transparent, grey, deep = deep_and_transparent_images
    shot, noise, label = synthetic_images
    images = [transparent, grey, deep, shot, noise, label]
    imagemagick = images.map { |image| ocr(image, without_vips({})) }
    env = logging_convert.merge(logging_vips)
    assert_equal(imagemagick, images.map { |image| ocr(image, env) })
    assert_equal ['rank stdin .pgm 3 3 4'] * 4, File.readlines(File.join(@dir, 'vips.log'), chomp: true)
    assert_includes convert_log, "#{grey} -colorspace Gray -depth 8 pgm:-"
    png = '-colorspace Gray -median 3 -define png:compression-level=0 png:-'
    assert_equal ["#{transparent} #{png}", "#{shot} #{png}"], convert_log.grep(/-median/)
  end

  # Runs a copy of the indexer that finds no Redmine, so it ends after its options, with the given PATH, on a pipe or
  # on a terminal; returns what it printed
  def indexer_output(path, *options, tty: false)
    extra = File.join(@dir, 'plugins', 'redmine_xapian', 'extra')
    FileUtils.mkdir_p extra
    FileUtils.cp INDEXER, extra
    command = [RbConfig.ruby, File.join(extra, 'xapian_indexer.rb'), *options]
    return IO.popen({ 'PATH' => path }, command, err: %i[child out], &:read) unless tty

    text = +''
    PTY.spawn({ 'PATH' => path }, *command) do |out, _in, pid|
      out.each_line { |line| text << line }
    rescue Errno::EIO
      nil
    ensure
      Process.wait pid
    end
    text
  end

  # The hint is for a person: on a terminal or with -v, not in a run from cron, and once per run
  def test_indexer_hints_at_vips_where_a_person_reads_it
    path = without_vips({})['PATH']
    hint = 'OCR: vips not found; the de-noising pass is faster with it (Debian/Ubuntu: apt install libvips-tools).'
    assert_equal 1, indexer_output(path, '-f', '-o', '-v').scan(hint).size, 'with -v'
    assert_equal 1, indexer_output(path, '-f', '-o', tty: true).scan(hint).size, 'on a terminal'
    assert_equal 0, indexer_output(path, '-f', '-o').scan(hint).size, 'from cron'
    assert_equal 0, indexer_output(path, '-f', '-v', tty: true).scan(hint).size, 'without -o'
    FileUtils.mkdir_p File.join(@dir, 'bin')
    File.write File.join(@dir, 'bin', 'vips'), "#!/bin/sh\n"
    File.chmod 0o755, File.join(@dir, 'bin', 'vips')
    assert_equal 0, indexer_output(path, '-f', '-o', '-v', tty: true).scan(hint).size, 'with vips'
  end

  # An error goes to stderr, also without -v and without a terminal, so that cron mails it when stdout goes to
  # /dev/null; the copy of the indexer finds no Redmine
  def test_errors_go_to_stderr_from_cron
    skip 'unzip or zip not installed' unless UNZIP_BIN && ZIP_BIN

    extra = File.join(@dir, 'plugins', 'redmine_xapian', 'extra')
    FileUtils.mkdir_p extra
    FileUtils.cp INDEXER, extra
    out, err, status = Open3.capture3(RbConfig.ruby, File.join(extra, 'xapian_indexer.rb'), '-f', stdin_data: '')
    assert_equal ['', 1], [out, status.exitstatus]
    assert_match %r{\Acannot load such file -- .*/config/environment}, err
    broken = zip_archive('broken', { 'ppt/slides/slide9.xml' => '<a:t>stale</a:t>' })
    out, err = capture_io { convert('broken.docx', broken, 'docx') }
    assert_equal ['', "Error: word/document.xml not read from #{File.join(@dir, 'broken.docx')}\n"], [out, err]
  end

  # Today's three passes of the script as they were before --ocr-strategy, to compare with "all"
  PASSES_BEFORE_STRATEGIES = '{ tesseract %f - 2>/dev/null; ' \
                             'if [ $(( $(identify -ping -format "%w*%h" %f"[0]" 2>/dev/null || echo 4000001) )) ' \
                             '-le 4000000 ]; then convert %f"[0]" -colorspace Gray -resize 200% -bordercolor white ' \
                             '-border 10 png:- 2>/dev/null | tesseract stdin - --psm 4 2>/dev/null; fi; ' \
                             'convert %f -colorspace Gray -median 3 png:- 2>/dev/null | ' \
                             'tesseract stdin - 2>/dev/null; }'

  # A screenshot with small text, and two photos over 4 megapixels: one of noise, one with a clear label
  def synthetic_images
    shot = File.join(@dir, 'screenshot.png')
    system CONVERT_BIN, '-size', '1366x768', 'xc:#f0f0f0', '-fill', '#3c78b4', '-draw', 'rectangle 0,0 1366,40',
           '-fill', 'black', '-pointsize', '12', '-annotate', '+12+758',
           'Cannot modify configuration settings while scanning', '-annotate', '+40+100',
           'Channel gain calibration offset', '-fill', 'white', '-pointsize', '16', '-annotate', '+12+26',
           'Controller settings', shot, exception: true
    noise = File.join(@dir, 'noise.jpg')
    system CONVERT_BIN, '-size', '2400x1800', '-seed', '7', 'xc:gray50', '+noise', 'Gaussian', '-blur', '0x2', noise,
           exception: true
    label = File.join(@dir, 'label.jpg')
    system CONVERT_BIN, '-size', '2400x1800', '-seed', '9', 'xc:#607050', '+noise', 'Gaussian', '-blur', '0x2',
           '-fill', 'white', '-draw', 'rectangle 600,700 1800,1050', '-fill', 'black', '-pointsize', '110',
           '-annotate', '+680+920', 'SERIAL NO 4711', label, exception: true
    [shot, noise, label]
  end

  # Puts a tesseract in front of the PATH that logs each call and runs the real one
  def logging_tesseract
    FileUtils.mkdir_p File.join(@dir, 'bin')
    File.write File.join(@dir, 'bin', 'tesseract'), <<~SH
      #!/bin/sh
      echo "$*" >> #{File.join(@dir, 'tesseract.log')}
      exec #{`which tesseract`.strip} "$@"
    SH
    File.chmod 0o755, File.join(@dir, 'bin', 'tesseract')
    { 'PATH' => "#{@dir}/bin:#{ENV.fetch('PATH', nil)}" }
  end

  def test_gated_reads_synthetic_images
    skip 'tesseract or imagemagick not installed' unless OCR_TOOLS

    shot, noise, label = synthetic_images
    env = logging_tesseract
    words = ocr(shot, env, strategy: 'gated').downcase.split(/[^a-z]+/)
    %w[cannot modify configuration settings while scanning channel calibration controller].each do |word|
      assert_includes words, word
    end
    assert_equal(['stdin -', 'stdin - --psm 4'], tesseract_log.drop(1).sort)
    assert_equal '', ocr(noise, env, strategy: 'gated').strip
    assert_equal 4, tesseract_calls, 'the photo without text was read once'
    words = ocr(label, env, strategy: 'gated', max_side: 1200).downcase.split(/[^a-z0-9]+/)
    assert_equal 2, words.count('4711'), 'the label was read twice'
    assert_equal 'stdin -', tesseract_log.last
    assert_equal 6, tesseract_calls
  end

  def test_all_reads_images_as_before
    skip 'tesseract or imagemagick not installed' unless OCR_TOOLS

    synthetic_images.each do |image|
      quoted = "'#{image.gsub("'") { "'\\''" }}'"
      before = IO.popen(['sh', '-c', PASSES_BEFORE_STRATEGIES.gsub('%f') { quoted }], err: File::NULL, &:read)
      assert_match(/[a-z]{4}/i, before) unless image.end_with?('noise.jpg')
      assert_equal before, ocr(image), "#{File.basename(image)} is read differently"
    end
  end

  # A screenshot with a transparent background and half transparent text, a grey scan, and a 16-bit picture
  def deep_and_transparent_images
    transparent = File.join(@dir, 'transparent.png')
    system CONVERT_BIN, '-size', '1100x500', 'xc:none', '-fill', 'black', '-pointsize', '40', '-annotate', '+20+100',
           'Transparent background 2468', '-fill', '#00008080', '-annotate', '+20+250', 'Half transparent words',
           "PNG32:#{transparent}", exception: true
    grey = File.join(@dir, 'grey.png')
    system CONVERT_BIN, '-size', '1000x400', 'xc:white', '-fill', 'gray30', '-pointsize', '40', '-annotate', '+20+100',
           'Grey scan of a page 1357', '-colorspace', 'Gray', '-depth', '8', grey, exception: true
    deep = File.join(@dir, 'deep.png')
    system CONVERT_BIN, '-size', '1200x500', 'gradient:white-#c0d0e0', '-fill', '#203040', '-pointsize', '40',
           '-annotate', '+20+100', 'Sixteen bits per sample 9753', '-alpha', 'off', '-depth', '16', deep,
           exception: true
    [transparent, grey, deep]
  end

  # The grey copies are no longer compressed PNG, and Tesseract still reads the same text from them
  def test_all_reads_deep_and_transparent_images_as_before
    skip 'tesseract or imagemagick not installed' unless OCR_TOOLS

    transparent, grey, deep = deep_and_transparent_images
    env = without_vips(logging_convert)
    [transparent, grey, deep].each do |image|
      quoted = "'#{image.gsub("'") { "'\\''" }}'"
      before = IO.popen(['sh', '-c', PASSES_BEFORE_STRATEGIES.gsub('%f') { quoted }], err: File::NULL, &:read)
      assert_match(/[a-z]{4} [a-z]{4}/i, before)
      assert_equal before, ocr(image, env), "#{File.basename(image)} is read differently"
    end
    enlarged = '[0] -colorspace Gray -resize 200% -bordercolor white -border 10 -alpha off'
    sixteen = '-channel All -evaluate and 65280 -evaluate multiply 1.00390625 +channel -depth 8 pgm:-'
    assert_equal ["#{transparent}#{enlarged} -depth 8 pgm:-",
                  "#{transparent} -colorspace Gray -median 3 -define png:compression-level=0 png:-",
                  "#{grey}#{enlarged} -depth 8 pgm:-",
                  "#{grey} -colorspace Gray -median 3 -depth 8 pgm:-",
                  "#{deep}#{enlarged} #{sixteen}",
                  "#{deep} -colorspace Gray -median 3 #{sixteen}"].sort, convert_log.sort
  end

  def test_omindex_goes_on_after_a_time_limit
    skip 'omindex or imagemagick not installed' unless OMINDEX_BIN && CONVERT_BIN

    files = File.join(@dir, 'files')
    FileUtils.mkdir_p files
    system CONVERT_BIN, '-size', '20x20', 'xc:white', File.join(files, 'a_slow.png'), exception: true
    system CONVERT_BIN, '-size', '20x20', 'xc:black', File.join(files, 'b.jpg'), exception: true
    words_found [%w[Serial 96]]
    env = fake_tesseract.merge('REDMINE_XAPIAN_OCR_CACHE' => File.join(@dir, 'cache'))
    FileUtils.mkdir_p File.join(@dir, 'cache')
    started = clock
    %w[english french].each do |lang|
      cmd = [OMINDEX_BIN, *ocr_filter.ocr_filters('gated', 2560, 2, false)]
      cmd.push '-s', lang, '--db', File.join(@dir, lang), files, '--url', '/', '--depth-limit=0'
      system env, *cmd, out: File::NULL, chdir: @dir, exception: true
      assert_match(/number of documents = 2/, `xapian-delve #{File.join(@dir, lang).shellescape}`)
      assert_match(/\bocrtext\b/, `xapian-delve -a #{File.join(@dir, lang).shellescape}`)
    end
    assert_operator clock - started, :<, 15, 'the slow image was read for each language'
    assert_equal 4, tesseract_calls, 'the slow image once, the other one three times, for two languages'
  end
end
