#include <iomanip>
#include <iostream>
#include <sstream>
#include <string>
int main(){for(double v:{2958916.0,1382400000.0,9007199254740991.0}){std::ostringstream report;report.precision(17);report<<v;if(std::stod(report.str())!=v)return 1;std::cout<<report.str()<<"\n";}std::ostringstream old;old<<2958916.0;if(std::stod(old.str())==2958916.0)return 2;std::cout<<"old_rounding_rejected="<<old.str()<<"\n";}
