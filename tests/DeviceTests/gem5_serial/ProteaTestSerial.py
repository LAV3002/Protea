from m5.objects.Serial import SerialDevice
from m5.SimObject import PyBindMethod


class ProteaTestSerial(SerialDevice):
    type = "ProteaTestSerial"
    cxx_class = "gem5::ProteaTestSerial"
    cxx_header = "protea_test_serial.hh"
    cxx_exports = [PyBindMethod("transcript")]
