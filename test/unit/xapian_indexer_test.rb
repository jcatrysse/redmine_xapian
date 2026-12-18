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
# constants point to a stub script; the OCR tests take OCR_COMMAND the same way. It needs no Redmine and runs on its
# own: ruby test/unit/xapian_indexer_test.rb

require 'minitest/autorun'
require 'shellwords'
require 'fileutils'
require 'tmpdir'

# Indexer text conversion test
class XapianIndexerTest < Minitest::Test
  INDEXER = File.expand_path('../../extra/xapian_indexer.rb', __dir__)
  UNZIP_BIN = ['/usr/bin/unzip', '/usr/local/bin/unzip'].find { |f| File.executable?(f) }
  ZIP_BIN = ['/usr/bin/zip', '/usr/local/bin/zip'].find { |f| File.executable?(f) }
  CONVERT_BIN = ['/usr/bin/convert', '/usr/local/bin/convert'].find { |f| File.executable?(f) }
  OMINDEX_BIN = ['/usr/bin/omindex', '/usr/local/bin/omindex'].find { |f| File.executable?(f) }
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

  # Runs the indexer's OCR filter on an image the way omindex does: through sh, %f as a quoted path
  def ocr(image, env = {})
    src = File.read(INDEXER, encoding: 'UTF-8')
    filter = Module.new
    filter.module_eval src[/^OCR_[A-Z]+ = .*?\n(?=OCR_FILTERS)/m]
    quoted = "'#{image.gsub("'") { "'\\''" }}'"
    IO.popen(env, ['sh', '-c', filter::OCR_COMMAND.gsub('%f') { quoted }], err: File::NULL, &:read)
  end

  # Puts a tesseract in front of the PATH that logs each call and prints a fixed text. It fails while the file "fail"
  # exists, and removes the cache directory while the file "vanish" exists, as the indexer does when it ends
  def fake_tesseract
    FileUtils.mkdir_p File.join(@dir, 'bin')
    File.write File.join(@dir, 'bin', 'tesseract'), <<~SH
      #!/bin/sh
      [ "$1" = stdin ] && cat > /dev/null
      echo "$*" >> #{File.join(@dir, 'tesseract.log')}
      [ -f #{File.join(@dir, 'vanish')} ] && rm -rf #{File.join(@dir, 'cache')}
      [ -f #{File.join(@dir, 'fail')} ] && exit 1
      echo "ocrtext pass"
    SH
    File.chmod 0o755, File.join(@dir, 'bin', 'tesseract')
    { 'PATH' => "#{@dir}/bin:#{ENV.fetch('PATH', nil)}" }
  end

  def tesseract_calls
    File.exist?(File.join(@dir, 'tesseract.log')) ? File.readlines(File.join(@dir, 'tesseract.log')).size : 0
  end

  def test_ocr_reads_small_text_in_a_status_bar
    skip 'tesseract or imagemagick not installed' unless OCR_TOOLS

    text = ocr(File.expand_path('../fixtures/files/ocr_status_bar.png', __dir__)).downcase.split(/[^a-z]+/)
    %w[cannot modify configuration settings while scanning].each { |word| assert_includes text, word }
  end

  def test_ocr_enlarges_small_images_only
    skip 'imagemagick not installed' unless CONVERT_BIN

    FileUtils.mkdir_p File.join(@dir, 'bin')
    log = File.join(@dir, 'convert.log')
    File.write File.join(@dir, 'bin', 'convert'), <<~SH
      #!/bin/sh
      echo "$*" >> #{log}
      exec #{CONVERT_BIN} "$@"
    SH
    File.chmod 0o755, File.join(@dir, 'bin', 'convert')
    env = { 'PATH' => "#{@dir}/bin:#{ENV.fetch('PATH', nil)}" }
    { 'small.png' => '1000x1000', 'large.png' => '2100x2000' }.each do |name, size|
      system CONVERT_BIN, '-size', size, 'xc:white', File.join(@dir, name), exception: true
      ocr File.join(@dir, name), env
    end
    calls = File.readlines(log, chomp: true)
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

    src = File.read(INDEXER, encoding: 'UTF-8')
    filter = Module.new
    filter.module_eval src[/^OCR_[A-Z]+ = .*?^end\.freeze\n/m]
    files = File.join(@dir, 'files')
    FileUtils.mkdir_p files
    system CONVERT_BIN, '-size', '20x20', 'xc:white', File.join(files, 'a.png'), exception: true
    FileUtils.cp File.join(files, 'a.png'), File.join(files, "it's $(touch pwned1)`touch pwned2`;touch pwned3.png")
    system CONVERT_BIN, '-size', '20x20', 'xc:black', File.join(files, 'b.gif'), exception: true
    env = fake_tesseract.merge('REDMINE_XAPIAN_OCR_CACHE' => File.join(@dir, 'cache'))
    FileUtils.mkdir_p File.join(@dir, 'cache')
    %w[english french dutch].each do |lang|
      cmd = Shellwords.split("#{OMINDEX_BIN} #{filter::OCR_FILTERS.join(' ')}")
      cmd.push '-s', lang, '--db', File.join(@dir, lang), files, '--url', '/', '--depth-limit=0'
      system env, *cmd, out: File::NULL, chdir: @dir, exception: true
      assert_match(/number of documents = 3/, `xapian-delve #{File.join(@dir, lang).shellescape}`)
      assert_match(/\bocrtext\b/, `xapian-delve -a #{File.join(@dir, lang).shellescape}`)
    end
    assert_nothing_ran
    assert_equal 6, tesseract_calls, 'two images, three passes each, for three languages'
  end
end
