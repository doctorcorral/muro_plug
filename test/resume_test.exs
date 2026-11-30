defmodule MuroPlug.ResumeTest do
  # The generated suite skips drip-resume, scan-resume*, and
  # header-end-resume because their normal forms are machine terms.
  # These tests run the emitted functions: a chopped header parks a
  # cursor, and the resume agrees with one scan of the whole buffer.
  use ExUnit.Case, async: true

  alias MuroPlug.Book
  alias MuroPlug.Step

  test "a chopped header parks the cursor and resumes to one parse" do
    pre = Step.dripPre()
    full = Step.dripFull()
    parked = Book.out(Step.drip1())
    st = Step.scan(pre)

    assert parked.phase == 0
    assert parked.read_more == 1
    assert parked.hend == 0
    assert parked.te == Step.packCur(st, byte_size(pre))
    assert parked.saw_cl == Step.packFl(st)
    assert parked.cl == Step.scanCL(st)
    assert Step.tagged(parked.te)
    assert Step.tagged(parked.saw_cl)

    once = Book.out(Step.dripOnce())
    assert Book.out(Step.drip2()) == once
    assert once.hend == Step.headerEnd(full)
    assert once.te == 0
    assert once.saw_cl == 0
    assert once.cl == 0
    refute Step.tagged(once.te)
  end

  test "a cursor parked on the blank-line CR resumes to the same parse" do
    cr = Step.dripCr()
    parked = Book.out(Step.dripCr1())
    st = Step.scan(cr)

    assert parked.hend == 0
    assert parked.te == Step.packCur(st, byte_size(cr))
    assert parked.saw_cl == Step.packFl(st)
    assert parked.cl == Step.scanCL(st)
    assert Step.tagged(parked.te)
    assert Step.dripCr2() == Step.dripOnce()
  end

  test "scanAt and headerEndFrom from a parked cursor match a scan from byte 0" do
    full = Step.dripFull()
    once = Step.scan(full)
    assert Step.headerEnd(full) == byte_size(full)

    for prefix <- [Step.dripPre(), Step.dripCr()] do
      st = Step.scan(prefix)
      cur = Step.packCur(st, byte_size(prefix))

      assert Step.scanAt(cur, Step.packFl(st), Step.scanCL(st), full) == once
      assert Step.headerEndFrom(full, cur) == Step.headerEnd(full)
    end

    assert Step.scanTail(full, 0, Step.blank()) == once
  end
end
